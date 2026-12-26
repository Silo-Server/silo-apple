#if !os(tvOS)
import SwiftUI

/// Shared reference state for the pinned chrome. Artwork parallax is driven by
/// a render-time `visualEffect`, so the native scroll view never has to publish
/// its high-frequency movement through SwiftUI state just to move the image.
@Observable
@MainActor
final class PhoneDetailScrollState {
    private(set) var offset: CGFloat = 0
    /// Whether the open Duo canvas's inline Play has scrolled off the top,
    /// so the toolbar rail shows its own Play. `DuoCanvasPlayRow` measures
    /// it, and it changes only when it crosses, so scrolling doesn't
    /// re-render the toolbar.
    private(set) var isHeroScrolledPast = false

    /// Takes an offset already folded by `phoneDetailScrollTracking`.
    func update(_ offset: CGFloat) {
        guard abs(offset - self.offset) >= 0.5 else { return }
        self.offset = offset
    }

    func setHeroScrolledPast(_ scrolledPast: Bool) {
        guard isHeroScrolledPast != scrolledPast else { return }
        isHeroScrolledPast = scrolledPast
    }

    /// Leaves `isHeroScrolledPast` to `DuoCanvasPlayRow`'s measurement, which
    /// follows the page back from the player at whatever position it kept.
    func reset() {
        offset = 0
    }
}

extension EnvironmentValues {
    @Entry var detailUsesDuoPortraitArtwork = false

    /// The open Duo canvas's scroll state, for `DuoCanvasPlayRow` to report
    /// whether its Play has scrolled off.
    @Entry var duoDetailScrollState: PhoneDetailScrollState? = nil
}

extension View {
    /// Feeds the native scroll offset into `state`. Nothing in the chrome
    /// changes below 150 points or above 480, so those plateaus fold onto
    /// their endpoints and the small chrome views stay untouched while their
    /// rendered output is static.
    func phoneDetailScrollTracking(_ state: PhoneDetailScrollState) -> some View {
        onScrollGeometryChange(for: CGFloat.self) { geometry in
            let offset = max(0, geometry.contentOffset.y + geometry.contentInsets.top)
            return offset <= 150 ? 0 : min(offset, 480)
        } action: { _, offset in
            state.update(offset)
        }
    }
}

/// The named native scroll coordinate space used by render-time parallax.
/// A name resolves to the nearest ancestor, so separately presented detail
/// cards cannot interfere with one another.
enum PhoneDetailScrollCoordinateSpace {
    static let name = "phone-detail-scroll"
}

/// Compact phones and the open Duo in portrait keep a blurred copy of the
/// movie or series artwork behind the page as the sharp hero scrolls away.
struct PhoneDetailPageSurface<Content: View>: View {
    let backdropURL: String?
    let backdropThumbhash: String?
    let enablesArtworkGlass: Bool
    /// Leaves the side safe-area insets to the content, which
    /// `PhoneDetailPageLayout` needs to keep a split page clear of the iPhone
    /// Duo's status-bar column. The backdrop always fills the window.
    var keepsSideSafeArea = false
    /// Artwork drawn here before `backdropURL`; see `AsyncImageView.fallbackUrl`.
    var fallbackBackdropURL: String? = nil
    /// The page's `PhoneDetailHero.compactArtworkHeightFactor`.
    var compactArtworkHeightFactor: CGFloat = 1
    @ViewBuilder let content: () -> Content

    #if os(macOS)
    @State private var pageHeight: CGFloat = 0
    #endif

    var body: some View {
        #if os(macOS)
        // The page keeps the leading inset so it is not laid out underneath
        // the Mac sidebar, while its backdrop still fills the window: a
        // backdrop that stopped at the inset would show a hard edge beside
        // the sidebar's rounded panel.
        content()
            .ignoresSafeArea(edges: .vertical)
            // The hero places its details column by the window's height.
            .environment(\.detailPageVisibleHeight, pageHeight)
            .background { backdrop.ignoresSafeArea() }
            // The page runs under the title bar, so its height includes it.
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
            } action: { pageHeight = $0 }
        #else
        ZStack {
            backdrop
                .ignoresSafeArea()
            content()
                .ignoresSafeArea(.all, edges: keepsSideSafeArea ? .vertical : .all)
        }
        .modifier(DetailPageTopSafeAreaReader())
        #endif
    }

    private var backdrop: some View {
        PhoneDetailPageBackdrop(
            url: backdropURL,
            thumbhash: backdropThumbhash,
            enablesArtworkGlass: enablesArtworkGlass,
            fallbackUrl: fallbackBackdropURL,
            compactArtworkHeightFactor: compactArtworkHeightFactor
        )
    }
}

/// `PhoneDetailPageSurface`'s backdrop. It keeps the sampled tint itself, so
/// the tint arriving redraws the backdrop and not the page in front of it.
private struct PhoneDetailPageBackdrop: View {
    let url: String?
    let thumbhash: String?
    let enablesArtworkGlass: Bool
    let fallbackUrl: String?
    let compactArtworkHeightFactor: CGFloat

    @State private var sampledTint: Color
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.detailUsesDuoPortraitArtwork) private var duoPortrait
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let defaultTint = Color.siloDefaultHeroTint

    init(
        url: String?,
        thumbhash: String?,
        enablesArtworkGlass: Bool,
        fallbackUrl: String?,
        compactArtworkHeightFactor: CGFloat
    ) {
        self.url = url
        self.thumbhash = thumbhash
        self.enablesArtworkGlass = enablesArtworkGlass
        self.fallbackUrl = fallbackUrl
        self.compactArtworkHeightFactor = compactArtworkHeightFactor
        // A tint sampled on an earlier visit, or known from the ThumbHash,
        // paints with the first frame instead of arriving after it.
        let cached = url.flatMap(URL.init(string:)).flatMap(HeroBackdropPalette.cachedTint(for:))
            ?? (PhoneDetailHeroLayout.isPhoneIdiom ? HeroBackdropPalette.tintColor(forThumbhash: thumbhash) : nil)
        _sampledTint = State(initialValue: cached ?? Self.defaultTint)
    }

    var body: some View {
        ZStack {
            Color.black

            if usesArtworkGlass, let url, !url.isEmpty {
                GeometryReader { geometry in
                    let artworkSize = PhoneDetailHeroLayout.pageBackdropSize(
                        forPage: geometry.size,
                        duoPortrait: duoPortrait,
                        factor: compactArtworkHeightFactor
                    )
                    AsyncImageView(
                        url: url,
                        thumbhash: thumbhash,
                        targetSize: artworkSize,
                        contentMode: .fill,
                        fallbackUrl: fallbackUrl
                    )
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    // Given a size, the view doesn't clip to its frame, and
                    // the blur would pull in artwork from beyond the page.
                    .clipped()
                    .scaleEffect(1.18)
                    .saturation(1.28)
                    .brightness(-0.10)
                    .blur(radius: 46, opaque: true)
                    .clipped()
                }
                .allowsHitTesting(false)

                if duoPortrait {
                    LinearGradient(
                        colors: [.black.opacity(0.40), .black.opacity(0.65)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                } else {
                    Color.black.opacity(0.28)
                }
                sampledTint.opacity(0.10)
                PhoneDetailGrainOverlay()
            } else {
                sampledTint.opacity(0.42)
            }
        }
        .task(id: url) { await sampleTint() }
    }

    private func sampleTint() async {
        guard let url, let parsed = URL(string: url) else {
            sampledTint = Self.defaultTint
            return
        }

        // Over the blurred copy the tint is only a faint wash, so it isn't
        // worth decoding the artwork again. Sampling the hero's decode would
        // keep all its pixels in memory for as long as it is cached.
        if usesArtworkGlass, let tint = HeroBackdropPalette.tintColor(forThumbhash: thumbhash) {
            sampledTint = tint
            return
        }

        if let cached = HeroBackdropPalette.cachedTint(for: parsed) {
            sampledTint = cached
        }
        if let tint = await HeroBackdropPalette.tintColor(for: parsed),
           !Task.isCancelled {
            sampledTint = tint
        }
    }

    private var usesArtworkGlass: Bool {
        guard enablesArtworkGlass, !reduceTransparency else { return false }
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
            && (horizontalSizeClass != .regular || duoPortrait)
        #else
        return false
        #endif
    }
}

#if !os(macOS)
/// Hands the page its top safe area, which content reaching under the status
/// bar can't read itself. Its own state, so the area settling as the detail
/// is presented updates only the views that read it.
private struct DetailPageTopSafeAreaReader: ViewModifier {
    @State private var topSafeArea: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.detailPageTopSafeArea, topSafeArea)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topSafeArea = $0 }
    }
}
#endif

/// A fixed one-device-pixel monochrome dither. At 1.4% opacity it is not meant
/// to read as a texture; it only breaks up 8-bit colour steps in large, slowly
/// changing gradients. The tiny tile is generated once and never animates.
private struct PhoneDetailGrainOverlay: View {
    var body: some View {
        if let texture = PhoneDetailGrainTexture.image {
            Image(decorative: texture, scale: 3)
                .resizable(resizingMode: .tile)
                .interpolation(.none)
                .blendMode(.overlay)
                .opacity(0.012)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private enum PhoneDetailGrainTexture {
    static let image: CGImage? = {
        let width = 96
        let height = 96
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        var pixels = [UInt8](repeating: 0, count: width * height)

        for index in pixels.indices {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            pixels[index] = UInt8(truncatingIfNeeded: seed >> 24)
        }

        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else {
            return nil
        }

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }()
}

/// What fills the hero's artwork slot. Video titles use their wide backdrop.
/// Books have only cover art, so `.cover` keeps the same slot but fills it
/// with a blurred wash of the cover and floats the sharp cover on top.
/// `aspectRatio` is the cover's width ÷ height.
enum PhoneDetailArtworkStyle: Equatable {
    case backdrop
    case cover(aspectRatio: CGFloat, placeholderSymbol: String)

    /// The mark a missing poster or cover shows.
    var placeholderSymbol: String {
        switch self {
        case .backdrop: ArtworkPlaceholderSymbol.fallback
        case .cover(_, let placeholderSymbol): placeholderSymbol
        }
    }
}

/// Artwork moves at roughly half foreground speed. Its translation and
/// scroll-linked dimming are render-time effects derived directly from the
/// native scroll geometry, avoiding an observable-state update and image-view
/// rebuild on every frame.
private struct PhoneDetailParallaxArtwork: View {
    let url: String?
    let thumbhash: String?
    let height: CGFloat
    let isEnabled: Bool
    var style: PhoneDetailArtworkStyle = .backdrop
    var fallbackUrl: String? = nil
    var statusColumnEdge: Edge.Set = .trailing
    var statusColumnWidth: CGFloat = 0

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let parallaxEnabled = usesParallax
        ZStack {
            artwork
                .frame(height: height)
                .frame(maxWidth: .infinity)
                .clipped()
                .visualEffect { content, proxy in
                    let minY = proxy.frame(in: .named(PhoneDetailScrollCoordinateSpace.name)).minY
                    let offset = min(max(0, -minY), 540)
                    return content.offset(
                        y: parallaxEnabled ? offset * 0.52 : 0
                    )
                }

            Color.black
                .visualEffect { content, proxy in
                    let minY = proxy.frame(in: .named(PhoneDetailScrollCoordinateSpace.name)).minY
                    let offset = min(max(0, -minY), 540)
                    return content.opacity(
                        parallaxEnabled
                            ? 0.30 * min(max(offset / 360, 0), 1)
                            : 0
                    )
                }
                .allowsHitTesting(false)
        }
        .frame(height: height)
        .clipped()
        .mask(artworkMask)
    }

    @ViewBuilder
    private var artwork: some View {
        switch style {
        case .backdrop:
            if let url, !url.isEmpty {
                AsyncImageView(url: url, thumbhash: thumbhash, contentMode: .fill, fallbackUrl: fallbackUrl)
            } else {
                Color.siloSurface
            }
        case .cover(let aspectRatio, let placeholderSymbol):
            // The cover clears the floating top controls and leaves the lower
            // part of the slot to the title, which overlays it as usual.
            PhoneDetailCoverArtwork(
                url: url,
                thumbhash: thumbhash,
                aspectRatio: aspectRatio,
                placeholderSymbol: placeholderSymbol,
                coverHeight: min(max(height * 0.48, 190), 250),
                coverTopInset: 100,
                fallbackUrl: fallbackUrl,
                statusColumnEdge: statusColumnEdge,
                statusColumnWidth: statusColumnWidth
            )
        }
    }

    private var usesParallax: Bool {
        guard isEnabled, !reduceMotion else { return false }
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
            && horizontalSizeClass != .regular
        #else
        return false
        #endif
    }

    private var artworkMask: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.72),
                .init(color: .black.opacity(0.76), location: 0.84),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// The parts of `PhoneDetailHero` a split or Duo landscape page lays out separately.
enum PhoneDetailHeroPane {
    /// The artwork, spread behind the whole page.
    case artwork
    /// Title, facts, and actions, for the glass sidebar.
    case sidebar
    /// Overview and credits, at the top of the content pane.
    case overview
    /// The whole hero, leading-aligned over the artwork, for the flat open
    /// iPhone Duo in landscape. Close, Remote, Rate and the secondary actions
    /// sit in iOS's trailing vertical toolbar instead.
    case duoCanvas
}

/// Chooses between `PhoneDetailHero`'s compact and expanded compositions.
/// Shared with the floating top chrome, which times its backing strip to the
/// hero it sits over.
enum PhoneDetailHeroLayout {
    /// Width at which regular-width detail pages switch from the compact
    /// phone hero stack to the editorial expanded layout. Lowered to 640pt so
    /// Open iPhone Duo portrait (`669 x 951pt`) gets the expanded layout
    /// instead of stretching the 540pt compact hero.
    static let expandedBreakpoint: CGFloat = 640

    static func usesExpandedLayout(
        availableWidth: CGFloat,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        if horizontalSizeClass == .compact, verticalSizeClass == .regular {
            return false
        }
        if availableWidth > 0 {
            return availableWidth >= expandedBreakpoint
        }
        return horizontalSizeClass == .regular
    }

    /// The open Duo and iPad movie and series pages centre the controls under
    /// full-width artwork. Compact windows keep the compact hero.
    static func usesCenteredColumn(
        isPhoneIdiom: Bool,
        isPadVideo: Bool = false,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        (isPhoneIdiom || isPadVideo) && horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    #if os(iOS)
    /// Keep other detail pages and the iPad app running on a Mac on their existing layouts.
    static func isPadVideo(
        itemType: String?,
        idiom: UIUserInterfaceIdiom,
        isiOSAppOnMac: Bool
    ) -> Bool {
        guard idiom == .pad, !isiOSAppOnMac, let itemType else { return false }
        return SiloMediaType.isMovieLibrary(itemType) || SiloMediaType.isSeries(itemType)
    }

    /// An iPhone, not an iPad and not an iPhone app running on a Mac.
    static var isPhoneIdiom: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && !ProcessInfo.processInfo.isiOSAppOnMac
    }
    #else
    static let isPhoneIdiom = false
    #endif

    /// The widest the centred column grows: Play, the actions, the overview
    /// and the playback selectors read as one block rather than spanning the
    /// page.
    static let centeredColumnWidth: CGFloat = 520

    /// Width of the centred column on a page `pageWidth` points wide; the
    /// full width until the page has been measured.
    static func centeredColumnWidth(forPageWidth pageWidth: CGFloat) -> CGFloat {
        guard pageWidth > 0 else { return centeredColumnWidth }
        return min(centeredColumnWidth, max(pageWidth - 2 * SiloTheme.safePadding, 0))
    }

    /// On the open Duo the artwork fills just over half the portrait screen,
    /// leaving room for the title, Play and the actions before scrolling.
    static func centeredArtworkHeight(forWidth width: CGFloat, duoPortrait: Bool) -> CGFloat {
        let width = width > 0 ? width : 669
        if duoPortrait { return min(width * 0.74, 500) }
        return min(max(width * 0.6, 360), 460)
    }

    /// Compact artwork height on the folded iPhone Duo. Its cover screen is
    /// wider than it is tall for a phone, so the width-derived height would
    /// push the overview off the first screen. A book cover keeps the full
    /// height: its cover stands above the title, and the shorter band would
    /// put the two on top of each other.
    ///
    /// Turned to landscape (Tent Mode) the screen is 466pt tall, so the band
    /// is shorter still to keep Play on the first screen.
    static func foldedDuoArtworkHeight(
        fullHeight: CGFloat,
        style: PhoneDetailArtworkStyle,
        verticalSizeClass: UserInterfaceSizeClass? = .regular
    ) -> CGFloat {
        guard case .backdrop = style else { return fullHeight }
        return min(fullHeight, verticalSizeClass == .compact ? 240 : 340)
    }

    /// How far a split page's sidebar floats in from the window's edges.
    static let splitSidebarMargin: CGFloat = 14

    /// Fallback corner radius for the split sidebar when the display corner
    /// doesn't demand a larger concentric radius (e.g. iPad / Mac).
    static let splitSidebarMinimumCornerRadius: CGFloat = 32

    /// Concentric corner radius for the split sidebar on an iPhone Duo's
    /// unfolded display (55pt display corners minus `splitSidebarMargin`),
    /// keeping the outer gap equidistant around both edges and corners.
    static var splitSidebarCornerRadius: CGFloat {
        isPhoneIdiom ? 55 - splitSidebarMargin : splitSidebarMinimumCornerRadius
    }

    /// Distance from the split sidebar's inner top/leading/trailing edges to
    /// the 44pt Close and Remote buttons so each 22pt-radius circle stays
    /// concentric with the sidebar's top corners (`radius - 22`).
    static var splitSidebarButtonInset: CGFloat {
        splitSidebarCornerRadius - SiloTheme.topBarIconHitSize / 2
    }

    /// Where the Close and Remote buttons sit from the page's top edge on a
    /// split detail page (`splitSidebarMargin + splitSidebarButtonInset`).
    static var splitCloseButtonInset: CGFloat {
        splitSidebarMargin + splitSidebarButtonInset
    }

    /// Width of the floating glass sidebar on a split detail page. Shared by
    /// `PhoneDetailSplitPage` and `PhoneDetailTopChrome` so Close and Remote
    /// stay concentric with the sidebar's top corners.
    static func splitSidebarWidth(forPageWidth width: CGFloat) -> CGFloat {
        min(max(width * 0.37, 340), 400)
    }

    /// Narrowest page that splits into a hero pane and a content pane.
    static let splitMinimumWidth: CGFloat = 760

    /// Wide windows have room for a canvas or split page. Compact-height
    /// phones keep the same page when rotating for playback.
    static func usesSplitLayout(pageSize: CGSize, verticalSizeClass: UserInterfaceSizeClass?) -> Bool {
        #if os(macOS)
        // Mac detail pages have their own header beside the sidebar.
        return false
        #else
        return verticalSizeClass == .regular
            && pageSize.width >= splitMinimumWidth
            && pageSize.width >= pageSize.height * 1.2
        #endif
    }

    #if os(iOS)
    /// iPad movies and series use the same canvas as the open Duo. Its
    /// actions go in the native top bar on iPad and the vertical bar on Duo.
    /// An active fold keeps the panes on opposite sides of the hinge.
    static func usesDuoLandscapeCanvas(
        isPhoneIdiom: Bool,
        isPadVideo: Bool = false,
        pageSize: CGSize,
        verticalSizeClass: UserInterfaceSizeClass?,
        hasVerticalEdgeBar: Bool,
        activeFold: ActiveFoldDivision?
    ) -> Bool {
        guard activeFold == nil, isPadVideo || (isPhoneIdiom && hasVerticalEdgeBar) else { return false }
        return usesSplitLayout(pageSize: pageSize, verticalSizeClass: verticalSizeClass)
    }
    #endif

    /// Height of the compact composition's artwork on a page `width` points
    /// wide. `DetailPrewarmer` decodes the hero at this size ahead of a tap.
    static func compactArtworkHeight(forWidth width: CGFloat, factor: CGFloat = 1) -> CGFloat {
        let width = width > 0 ? width : 390
        return min(max(width * 1.18, 430), 540) * factor
    }

    /// The size to decode the blurred copy behind a page at. In portrait it
    /// is the size the hero draws its artwork at, so one decode serves both.
    /// The iPhone Duo's folded and landscape heroes have sizes of their own,
    /// so there the copy keeps the page's.
    static func pageBackdropSize(forPage page: CGSize, duoPortrait: Bool, factor: CGFloat) -> CGSize {
        // The folded Duo's page is 1.46 times as tall as wide, every other
        // iPhone's at least 1.78 times. The open Duo's is 1.42 in portrait.
        guard page.height > page.width * (duoPortrait ? 1 : 1.6) else { return page }
        let height = duoPortrait
            ? centeredArtworkHeight(forWidth: page.width, duoPortrait: true) * factor
            : compactArtworkHeight(forWidth: page.width, factor: factor)
        return CGSize(width: page.width, height: height)
    }

    /// Height of the title logo over compact artwork `artworkHeight` tall.
    static func compactLogoHeight(forArtworkHeight artworkHeight: CGFloat) -> CGFloat {
        min(max(artworkHeight * 0.24, 104), 138)
    }

    /// Side inset of the title logo in the compact composition.
    static let compactTitleInset: CGFloat = 28
}

#if os(macOS)
private enum MacDetailMetrics {
    /// Width of the poster beside a detail page's title and facts.
    static let posterWidth: CGFloat = 230
    /// Widest the detail page's title, facts and synopsis column may grow.
    static let textWidth: CGFloat = 620
    /// Space above the detail header's poster, clearing the window's title bar.
    static let topInset: CGFloat = 72
    /// Where a detail page's details column would like to start, as a
    /// fraction of the page's height, when the title has a backdrop. The
    /// poster stays at `topInset`.
    static let columnTopFraction: CGFloat = 0.2
    /// The lowest the details column starts, for very tall windows.
    static let columnMaxTop: CGFloat = 240
    /// Room the details column leaves below the header on the first screen:
    /// a series' season posters, its episode heading, and the top of the
    /// episode row.
    static let belowHeaderReserve: CGFloat = 370
    /// How much slower than the page the detail backdrop scrolls away.
    static let backdropParallax: CGFloat = 0.3
}
#endif

/// Artwork-led mobile detail header used inside the bottom-presented detail
/// card. Compact widths use the approved portrait composition: sharp artwork,
/// title art at its lower edge, then metadata and actions. Wide iPad panes use
/// the same ingredients in a touch-first editorial split rather than stretching
/// the phone stack or reusing television geometry.
struct PhoneDetailHero<Actions: View, BelowOverview: View>: View {
    let title: String
    let logoUrl: String?
    let posterUrl: String?
    let posterThumbhash: String?
    let backdropUrl: String?
    let backdropThumbhash: String?
    let eyebrow: String?
    let sourceTokens: [String]
    let ratingChip: String?
    let overview: String?
    let factsLine: [DetailHeroFactToken]
    /// External ratings in server order, shown as a row under the facts: the
    /// first `DisplayRating.phoneLimit` on one line in the compact layout,
    /// all of them in the expanded one.
    var ratings: [DisplayRating] = []
    var creditText: String? = nil
    /// Overlay metadata used to add the advisory-age badge when the active
    /// profile has enabled it.
    let overlayData: OverlayData?
    var enablesArtworkParallax = false
    var artworkStyle: PhoneDetailArtworkStyle = .backdrop
    /// Set when the hero supplies one part of a split page (see
    /// `PhoneDetailHeroLayout.usesSplitLayout`). `belowOverview` is not drawn
    /// in any part; the page places it in the content pane.
    var pane: PhoneDetailHeroPane? = nil
    /// Scales the compact (iPhone) artwork's height. A page whose content
    /// matters more than its art, such as a box set's movies, passes less
    /// than 1 so that content starts in the first screen.
    var compactArtworkHeightFactor: CGFloat = 1
    /// Sizes the regular-width (iPad and Mac) hero to its text and actions
    /// rather than the fixed backdrop height, with the backdrop filling
    /// whatever height that is. For the same pages as
    /// `compactArtworkHeightFactor`.
    var fitsRegularHeroToContent = false
    /// Artwork a card seed drew in the hero and poster slots before this
    /// detail's own, shown while those load. See `AsyncImageView.fallbackUrl`.
    var fallbackArtworkUrl: String? = nil
    var fallbackPosterUrl: String? = nil
    /// The viewer's own rating, drawn after the external scores on their
    /// line. Only movie and series pages that can rate pass it.
    var personalRating: PhoneRatingSlot? = nil
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let belowOverview: () -> BelowOverview

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.detailPageTopSafeArea) private var detailPageTopSafeArea
    @Environment(\.detailUsesDuoPortraitArtwork) private var duoPortrait
    @Environment(\.detailUsesCenteredColumn) private var detailUsesCenteredColumn
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(\.statusColumn) private var statusColumn
    #endif
    /// Rating scores follow Dynamic Type from their 15pt default.
    @ScaledMetric(relativeTo: .subheadline) private var ratingSize: CGFloat = 15
    @State private var availableWidth: CGFloat = 0
    /// The page's width before the hero has measured its own.
    @Environment(\.detailPageWidthHint) private var pageWidthHint
    @State private var showFullOverview = false
    #if os(macOS)
    @Environment(\.detailPageVisibleHeight) private var macPageHeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The Mac header's details column, measured without its offset.
    @State private var macDetailsHeight: CGFloat = 0
    #endif
    @ObservedObject private var advisoryAgePreference = AdvisoryAgePreferenceStore.shared

    var body: some View {
        Group {
            #if os(macOS)
            macHeader
            #else
            if let pane {
                switch pane {
                case .artwork: paneArtwork
                case .sidebar: paneSidebar
                case .overview: paneOverview
                case .duoCanvas: paneDuoCanvas
                }
            } else if usesCenteredColumn {
                centeredHeader
            } else if usesExpandedLayout || usesDuoCoverLandscapeBookHeader {
                expandedHeader
            } else {
                compactHeader
            }
            #endif
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            // A measurement matching the hint the first layout used changes
            // nothing, so storing it would only rebuild the hero.
            guard abs(width - layoutWidth) > 1 else { return }
            availableWidth = width
        }
        .task(id: overlayData?.advisoryAge) {
            guard (overlayData?.advisoryAge ?? 0) > 0 else { return }
            await advisoryAgePreference.hydrateIfNeeded()
        }
    }

    /// The measured width, else the presenter's hint until it is measured.
    private var layoutWidth: CGFloat {
        availableWidth > 0 ? availableWidth : pageWidthHint
    }

    private var usesExpandedLayout: Bool {
        PhoneDetailHeroLayout.usesExpandedLayout(
            availableWidth: layoutWidth,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        )
    }

    /// A book cover above its title fills the iPhone Duo's cover display in
    /// landscape (Tent Mode), so the cover goes beside the title there.
    private var usesDuoCoverLandscapeBookHeader: Bool {
        isCoverArtwork && isBesideStatusColumn && verticalSizeClass == .compact
    }

    // MARK: - Compact iPhone layout

    private var compactHeader: some View {
        VStack(spacing: 0) {
            compactArtwork(
                height: compactArtworkHeight,
                logoHeight: compactLogoHeight
            )

            VStack(spacing: 16) {
                metadataBlock(alignment: .center, textAlignment: .center, isCompact: true)

                actions()
                    .padding(.top, 2)

                // The column's width, inside the padding below.
                overviewBlock(
                    width: layoutWidth - 2 * SiloTheme.safePadding,
                    textAlignment: isBesideStatusColumn ? .center : .leading
                )
                creditBlock(alignment: isBesideStatusColumn ? .center : .leading)
                belowOverview()
            }
            .padding(.horizontal, SiloTheme.safePadding)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
    }

    /// Full-width artwork with the title centred on its lower edge.
    /// `titleWidth` caps the title, as the centred column does.
    private func compactArtwork(
        height: CGFloat,
        logoHeight: CGFloat,
        titleWidth: CGFloat = .infinity
    ) -> some View {
        ZStack(alignment: .bottom) {
            PhoneDetailParallaxArtwork(
                url: resolvedArtworkURL,
                thumbhash: resolvedArtworkThumbhash,
                height: height,
                isEnabled: enablesArtworkParallax,
                style: artworkStyle,
                fallbackUrl: resolvedFallbackArtworkURL,
                statusColumnEdge: statusColumnEdge,
                statusColumnWidth: statusColumnWidth
            )

            LinearGradient(
                colors: [Color.black.opacity(0.34), .clear],
                startPoint: .top,
                endPoint: .center
            )
            .allowsHitTesting(false)

            titleBlock(textAlignment: .center, logoHeight: logoHeight)
                .frame(maxWidth: titleWidth)
                .padding(.horizontal, PhoneDetailHeroLayout.compactTitleInset)
                .padding(statusColumnEdge, statusColumnWidth)
                .padding(.bottom, 6)
        }
        .frame(height: height)
        .modifier(DetailHeroTopCardClip())
        // The artwork runs under the iPhone Duo's status column; the title
        // stays centred on the page beside it.
        .padding(statusColumnEdge, -statusColumnWidth)
        .accessibilityElement(children: .contain)
    }

    private var isBesideStatusColumn: Bool {
        #if os(iOS)
        statusColumn != nil
        #else
        false
        #endif
    }

    private var statusColumnEdge: Edge.Set {
        #if os(iOS)
        statusColumn?.edgeSet ?? .trailing
        #else
        .trailing
        #endif
    }

    private var statusColumnWidth: CGFloat {
        #if os(iOS)
        statusColumn?.width ?? 0
        #else
        0
        #endif
    }

    private var compactArtworkHeight: CGFloat {
        // The hint sizes the first layout as the measured width will, so the
        // artwork and everything under it are not placed twice.
        let height = PhoneDetailHeroLayout.compactArtworkHeight(
            forWidth: layoutWidth,
            factor: compactArtworkHeightFactor
        )
        #if os(iOS)
        if statusColumn != nil, horizontalSizeClass == .compact {
            return PhoneDetailHeroLayout.foldedDuoArtworkHeight(
                fullHeight: height,
                style: artworkStyle,
                verticalSizeClass: verticalSizeClass
            )
        }
        #endif
        return height
    }

    private var compactLogoHeight: CGFloat {
        PhoneDetailHeroLayout.compactLogoHeight(forArtworkHeight: compactArtworkHeight)
    }

    // MARK: - Centred column (open iPhone Duo, portrait)

    /// Book covers keep the editorial cover header, which already fills
    /// the width with the cover beside the text.
    private var usesCenteredColumn: Bool {
        guard detailUsesCenteredColumn, case .backdrop = artworkStyle else { return false }
        return true
    }

    /// The compact composition at the open Duo's width: full-width artwork
    /// with the title on its lower edge, then the facts, actions, overview
    /// and selectors in one centred column.
    private var centeredHeader: some View {
        let artworkHeight = PhoneDetailHeroLayout.centeredArtworkHeight(forWidth: layoutWidth, duoPortrait: duoPortrait)
            * compactArtworkHeightFactor
        let columnWidth = PhoneDetailHeroLayout.centeredColumnWidth(forPageWidth: layoutWidth)
        return VStack(spacing: 0) {
            compactArtwork(
                height: artworkHeight,
                logoHeight: PhoneDetailHeroLayout.compactLogoHeight(forArtworkHeight: artworkHeight),
                titleWidth: columnWidth
            )

            VStack(spacing: 16) {
                metadataBlock(alignment: .center, textAlignment: .center, isCompact: true)

                actions()
                    .padding(.top, 2)

                overviewBlock(width: columnWidth, textAlignment: .center)
                creditBlock(alignment: .center)
                belowOverview()
            }
            .frame(maxWidth: columnWidth)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Split page parts

    /// The sidebar of a split page: title, facts, and actions, centred in
    /// the glass panel the page draws around them, as on the iPhone.
    /// Cover-forward items (audiobooks) anchor their crisp cover right above
    /// the title inside the sidebar so the right pane opens cleanly on
    /// Chapters and synopsis instead of pushing them below a floating cover.
    private var paneSidebar: some View {
        VStack(spacing: 16) {
            if case .cover(let aspectRatio, let placeholderSymbol) = artworkStyle {
                let height: CGFloat = 148
                let width = height * max(aspectRatio, 0.5)
                AsyncImageView(
                    url: resolvedArtworkURL ?? "",
                    thumbhash: resolvedArtworkThumbhash,
                    targetSize: CGSize(width: width, height: height),
                    contentMode: .fill,
                    placeholderStyle: .artwork,
                    placeholderSymbol: placeholderSymbol,
                    fallbackUrl: resolvedFallbackArtworkURL
                )
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.42), radius: 18, y: 10)
                .accessibilityHidden(true)
            }

            // Smaller than the compact logo: the sidebar is narrow and shares
            // the display's height with the facts, actions, and selectors.
            titleBlock(textAlignment: .center, logoHeight: 84)
            metadataBlock(alignment: .center, textAlignment: .center, isCompact: true)
            actions()
                .padding(.top, 2)
        }
        .preference(key: SplitSidebarOwnsCoverKey.self, value: isCoverArtwork)
    }

    private var isCoverArtwork: Bool {
        if case .cover = artworkStyle { return true }
        return false
    }

    /// The overview and credits, which open the content pane.
    private var paneOverview: some View {
        VStack(alignment: .leading, spacing: 10) {
            overviewBlock()
            creditBlock(alignment: .leading)
        }
    }

    /// The open Duo landscape hero: title, a one-line metadata strip, a
    /// three-line overview, and Play with its track droplets. The page sets
    /// it low so the top of the artwork stays clear.
    @ViewBuilder
    private var paneDuoCanvas: some View {
        if case .cover(let aspectRatio, let placeholderSymbol) = artworkStyle {
            duoCanvasCoverHero(aspectRatio: aspectRatio, placeholderSymbol: placeholderSymbol)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                duoCanvasEyebrow

                titleBlock(textAlignment: .leading, logoHeight: 62)
                    .frame(maxWidth: 400, alignment: .leading)

                duoCanvasMetadataBlock

                overviewBlock(width: 540, textAlignment: .leading)
                    .frame(maxWidth: 540, alignment: .leading)

                creditBlock(alignment: .leading)
                    .frame(maxWidth: 540, alignment: .leading)

                belowOverview()
                    .frame(maxWidth: 540, alignment: .leading)

                actions()
                    .padding(.top, 4)
            }
            .frame(maxWidth: 760, alignment: .leading)
            .preference(key: SplitSidebarOwnsCoverKey.self, value: false)
        }
    }

    @ViewBuilder
    private var duoCanvasEyebrow: some View {
        if let eyebrow, !eyebrow.isEmpty {
            Text(eyebrow.uppercased(with: locale))
                .siloScaledFont(size: 11, weight: .bold, relativeTo: .caption2)
                .tracking(1.2)
                .foregroundStyle(Color.siloOnSurface.opacity(0.72))
        }
    }

    /// Pairs facts, certification badges, and external scores onto one compact
    /// horizontal strip on Open Duo landscape so the hero stays low and leaves
    /// more backdrop open above it, falling back to stacked rows when narrow or
    /// at Accessibility Dynamic Type sizes.
    @ViewBuilder
    private var duoCanvasMetadataBlock: some View {
        let hasFacts = !metadataTokens.isEmpty || !ratingChips.isEmpty
        if hasFacts || !ratings.isEmpty {
            if !dynamicTypeSize.isAccessibilitySize, hasFacts, !ratings.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 14) {
                        HStack(spacing: 8) {
                            metadataText(textAlignment: .leading)
                                .lineLimit(1)
                            ratingView
                        }
                        RatingsRow(ratings: ratings, size: ratingSize, alignment: .leading)
                            .foregroundStyle(Color.siloOnSurface)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    metadataBlock(
                        alignment: .leading,
                        textAlignment: .leading,
                        isCompact: false,
                        includesPersonalRating: false
                    )
                }
            } else {
                metadataBlock(
                    alignment: .leading,
                    textAlignment: .leading,
                    isCompact: false,
                    includesPersonalRating: false
                )
            }
        }
    }

    /// Cover-forward variant of `paneDuoCanvas` for audiobooks without wide
    /// backdrop art: crisp square cover beside the title, facts, synopsis, and
    /// Play control so Chapters begin cleanly above the fold.
    private func duoCanvasCoverHero(aspectRatio: CGFloat, placeholderSymbol: String) -> some View {
        let coverHeight: CGFloat = 156
        let coverWidth = coverHeight * max(aspectRatio, 0.5)
        return HStack(alignment: .top, spacing: 22) {
            AsyncImageView(
                url: resolvedArtworkURL ?? "",
                thumbhash: resolvedArtworkThumbhash,
                targetSize: CGSize(width: coverWidth, height: coverHeight),
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: placeholderSymbol,
                fallbackUrl: resolvedFallbackArtworkURL
            )
            .frame(width: coverWidth, height: coverHeight)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.45), radius: 22, y: 12)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 10) {
                duoCanvasEyebrow

                titleBlock(textAlignment: .leading, logoHeight: 72)
                metadataBlock(
                    alignment: .leading,
                    textAlignment: .leading,
                    isCompact: false,
                    includesPersonalRating: false
                )
                overviewBlock(width: 480, textAlignment: .leading)
                creditBlock(alignment: .leading)
                belowOverview()
                actions()
                    .padding(.top, 2)
            }
            .frame(maxWidth: 520, alignment: .leading)
        }
        .preference(key: SplitSidebarOwnsCoverKey.self, value: true)
    }

    /// The artwork the page spreads across the whole window, from edge to
    /// edge under the sidebar and the content pane.
    private var paneArtwork: some View {
        Group {
            if case .cover(let aspectRatio, let placeholderSymbol) = artworkStyle {
                // The crisp cover lives inside `paneSidebar`, so the full-bleed
                // background renders only the ambient cover wash while the
                // right pane opens directly on Chapters and About.
                PhoneDetailCoverArtwork(
                    url: resolvedArtworkURL,
                    thumbhash: resolvedArtworkThumbhash,
                    aspectRatio: aspectRatio,
                    placeholderSymbol: placeholderSymbol,
                    coverHeight: 0,
                    coverTopInset: nil,
                    fallbackUrl: resolvedFallbackArtworkURL
                )
            } else {
                artwork
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Expanded iPad / Open Duo Portrait layout

    @ViewBuilder
    private var expandedHeader: some View {
        if case .cover(let aspectRatio, let placeholderSymbol) = artworkStyle {
            expandedCoverHeader(aspectRatio: aspectRatio, placeholderSymbol: placeholderSymbol)
        } else if fitsRegularHeroToContent {
            expandedText
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(alignment: .topLeading) { expandedArtwork(fillsHeight: true) }
                .modifier(DetailHeroTopCardClip())
        } else {
            ZStack(alignment: .topLeading) {
                expandedArtwork(fillsHeight: false)
                expandedText
            }
            .frame(maxWidth: .infinity, minHeight: 550, alignment: .topLeading)
            .modifier(DetailHeroTopCardClip())
        }
    }

    /// Editorial cover-forward header for Open Duo Portrait (`669pt`) and
    /// iPad portrait: square cover beside title/metadata/actions over a soft
    /// cover wash so chapters start cleanly above the fold.
    private func expandedCoverHeader(aspectRatio: CGFloat, placeholderSymbol: String) -> some View {
        let coverHeight: CGFloat = layoutWidth >= 780 ? 210 : 172
        let coverWidth = coverHeight * max(aspectRatio, 0.5)
        return HStack(alignment: .top, spacing: 24) {
            AsyncImageView(
                url: resolvedArtworkURL ?? "",
                thumbhash: resolvedArtworkThumbhash,
                targetSize: CGSize(width: coverWidth, height: coverHeight),
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: placeholderSymbol,
                fallbackUrl: resolvedFallbackArtworkURL
            )
            .frame(width: coverWidth, height: coverHeight)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.45), radius: 22, y: 12)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 12) {
                if let eyebrow, !eyebrow.isEmpty {
                    Text(eyebrow.uppercased(with: locale))
                        .siloScaledFont(size: 11, weight: .bold, relativeTo: .caption2)
                        .tracking(1.2)
                        .foregroundStyle(Color.siloOnSurface.opacity(0.7))
                }

                titleBlock(textAlignment: .leading, logoHeight: 96)
                metadataBlock(alignment: .leading, textAlignment: .leading, isCompact: false)
                overviewBlock()
                creditBlock(alignment: .leading)
                belowOverview()
                actions()
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, expandedHorizontalPadding)
        .padding(.top, max(76, detailPageTopSafeArea + 68))
        .padding(.bottom, 28)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        // The wash runs under the iPhone Duo's status column; the text stays
        // on the page beside it.
        .padding(statusColumnEdge, statusColumnWidth)
        .background {
            PhoneDetailCoverArtwork(
                url: resolvedArtworkURL,
                thumbhash: resolvedArtworkThumbhash,
                aspectRatio: aspectRatio,
                placeholderSymbol: placeholderSymbol,
                coverHeight: 0,
                coverTopInset: nil,
                fallbackUrl: resolvedFallbackArtworkURL
            )
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.72),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .allowsHitTesting(false)
        }
        .modifier(DetailHeroTopCardClip())
        .padding(statusColumnEdge, -statusColumnWidth)
    }

    private var expandedText: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let eyebrow, !eyebrow.isEmpty {
                Text(eyebrow.uppercased(with: locale))
                    .siloScaledFont(size: 11, weight: .bold, relativeTo: .caption2)
                    .tracking(1.2)
                    .foregroundStyle(Color.siloOnSurface.opacity(0.7))
            }

            titleBlock(textAlignment: .leading, logoHeight: 122)
                .frame(maxWidth: 430, alignment: .leading)

            metadataBlock(alignment: .leading, textAlignment: .leading, isCompact: false)
            overviewBlock()
            creditBlock(alignment: .leading)
            belowOverview()

            actions()
                .padding(.top, 2)
        }
        .frame(maxWidth: expandedEditorialWidth, alignment: .leading)
        .padding(.leading, expandedHorizontalPadding)
        .padding(.top, max(88, detailPageTopSafeArea + 68))
        .padding(.bottom, 38)
    }

    /// `fillsHeight` stretches the artwork to the hero's full height; otherwise
    /// it keeps a 16:9 frame inside the fixed 550pt hero.
    private func expandedArtwork(fillsHeight: Bool) -> some View {
        GeometryReader { geometry in
            artwork
                .frame(
                    width: geometry.size.width * 0.66,
                    height: fillsHeight
                        ? geometry.size.height
                        : min(550, geometry.size.width * 0.66 * 9 / 16)
                )
                .clipped()
                .mask(expandedArtworkMask)
                .frame(
                    width: geometry.size.width,
                    height: fillsHeight ? geometry.size.height : 550,
                    alignment: .topTrailing
                )
        }
        .allowsHitTesting(false)
    }

    private var expandedArtworkMask: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.52),
                .init(color: .clear, location: 1),
            ],
            startPoint: .trailing,
            endPoint: .leading
        )
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.74),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private var expandedEditorialWidth: CGFloat {
        min(max(layoutWidth * 0.48, min(layoutWidth - expandedHorizontalPadding * 2, 360)), 560)
    }

    private var expandedHorizontalPadding: CGFloat {
        if layoutWidth >= 1_000 { return 56 }
        if layoutWidth >= 740 { return 40 }
        return 28
    }

    #if os(macOS)
    // MARK: - Mac layout

    /// Desktop composition: the backdrop runs the full width behind the
    /// header, with the poster on the leading side and the title, facts,
    /// synopsis, and actions in a column beside it. With a backdrop, the
    /// column starts lower than the poster (see `macDetailsOffset`) so more
    /// of the art shows above it. The header ends below whichever of the two
    /// ends lower.
    private var macHeader: some View {
        let offset = macDetailsOffset
        return macContent(detailsOffset: offset)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(alignment: .top) {
                macBackdrop(detailsTop: MacDetailMetrics.topInset + offset)
            }
    }

    /// How much lower than the poster the details column starts. With a
    /// backdrop, enough to put the column's top about a fifth of the way down
    /// the page (capped for very tall windows), but never so much that the
    /// column and `belowHeaderReserve` below it (a series' seasons
    /// and the top of its episode row) stop fitting on the first screen.
    /// Box sets, which want their movies on the first screen, and titles
    /// without a backdrop keep the column level with the poster.
    private var macDetailsOffset: CGFloat {
        guard !fitsRegularHeroToContent,
              case .backdrop = artworkStyle,
              nonEmpty(backdropUrl) != nil,
              macPageHeight > 0 else { return 0 }
        let inset = MacDetailMetrics.topInset
        let preferredTop = min(
            macPageHeight * MacDetailMetrics.columnTopFraction,
            MacDetailMetrics.columnMaxTop
        )
        let roomBelow = macPageHeight - inset - macDetailsHeight
            - SiloTheme.padding - MacDetailMetrics.belowHeaderReserve
        return max(0, min(preferredTop - inset, roomBelow))
    }

    private func macContent(detailsOffset: CGFloat) -> some View {
        HStack(alignment: .top, spacing: SiloTheme.largePadding) {
            macPoster

            VStack(alignment: .leading, spacing: 12) {
                if let eyebrow, !eyebrow.isEmpty {
                    Text(eyebrow.uppercased(with: locale))
                        .font(.siloCaption.weight(.bold))
                        .tracking(SiloTheme.macSidebarHeadingTracking)
                        .foregroundStyle(Color.siloOnSurface.opacity(0.7))
                }

                macTitle
                metadataBlock(alignment: .leading, textAlignment: .leading, isCompact: false)
                overviewBlock()
                creditBlock(alignment: .leading)
                belowOverview()
                actions()
            }
            .frame(maxWidth: MacDetailMetrics.textWidth, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard abs(height - macDetailsHeight) > 1 else { return }
                macDetailsHeight = height
            }
            .padding(.top, detailsOffset)
        }
        // Same gutter as the rows below, so the poster lines up with them.
        .padding(.horizontal, SiloTheme.padding)
        .padding(.top, MacDetailMetrics.topInset)
        .padding(.bottom, SiloTheme.padding)
    }

    /// The backdrop behind the whole header, open above the details column.
    /// From there down it darkens toward the bottom and a little on the
    /// leading side so the text reads, then fades into the page surface.
    /// It scrolls with the page, drifting a little slower than the text.
    /// Cover-style titles (audiobooks) have no backdrop and show the page
    /// surface.
    @ViewBuilder
    private func macBackdrop(detailsTop: CGFloat) -> some View {
        if case .backdrop = artworkStyle, let url = nonEmpty(backdropUrl) {
            let parallax = reduceMotion ? 0 : MacDetailMetrics.backdropParallax
            GeometryReader { proxy in
                // Where the details column starts, as a fraction of the backdrop.
                let detailsStart = min(max(detailsTop / max(proxy.size.height, 1), 0), 0.8)
                // Where the details column ends across, as a fraction of the width.
                let detailsEnd = min(macDetailsTrailingEdge / max(proxy.size.width, 1), 1)
                AsyncImageView(url: url, thumbhash: backdropThumbhash, contentMode: .fill, fallbackUrl: fallbackArtworkUrl)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .visualEffect { content, proxy in
                        let minY = proxy.frame(in: .named(PhoneDetailScrollCoordinateSpace.name)).minY
                        return content.offset(y: max(0, -minY) * parallax)
                    }
                    .clipped()
                    .overlay { macBackdropShade(detailsStart: detailsStart, detailsEnd: detailsEnd) }
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: 0.55),
                                .init(color: .black.opacity(0.6), location: 0.8),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// The details column's trailing edge, measured from the header's
    /// leading edge, when the column is at its widest.
    private var macDetailsTrailingEdge: CGFloat {
        SiloTheme.padding + MacDetailMetrics.posterWidth + SiloTheme.largePadding
            + MacDetailMetrics.textWidth
    }

    /// A light shade at the very top for the toolbar's back button, nothing
    /// over the art above the details, then a leading-side shade behind them
    /// from just above the column down, and a bottom-up shade over the
    /// header's lower half, where the selectors and Play sit. The leading
    /// shade ends a little past `detailsEnd`, the column's trailing edge, so
    /// the art beyond the text stays clear.
    private func macBackdropShade(detailsStart: CGFloat, detailsEnd: CGFloat) -> some View {
        let shadeStart = max(detailsStart - 0.08, 0.06)
        return ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.3), location: 0),
                    .init(color: .clear, location: min(0.1, shadeStart)),
                    .init(color: .clear, location: 0.45),
                    .init(color: .black.opacity(0.35), location: 0.75),
                    .init(color: .black.opacity(0.55), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.65), location: 0),
                    .init(color: .black.opacity(0.5), location: detailsEnd * 0.55),
                    .init(color: .black.opacity(0.35), location: detailsEnd),
                    .init(color: .clear, location: min(detailsEnd + 0.18, 1)),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .mask {
                LinearGradient(
                    colors: [.clear, .black],
                    startPoint: UnitPoint(x: 0.5, y: shadeStart),
                    endPoint: UnitPoint(x: 0.5, y: min(detailsStart + 0.08, 1))
                )
            }
        }
    }

    @ViewBuilder
    private var macPoster: some View {
        if let url = nonEmpty(posterUrl) {
            let size = macPosterSize
            AsyncImageView(
                url: url,
                thumbhash: posterThumbhash,
                targetSize: size,
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: artworkStyle.placeholderSymbol,
                fallbackUrl: fallbackPosterUrl
            )
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cardCornerRadius, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
            .accessibilityHidden(true)
        }
    }

    private var macPosterSize: CGSize {
        let width = MacDetailMetrics.posterWidth
        if case .cover(let aspectRatio, _) = artworkStyle, aspectRatio > 0 {
            return CGSize(width: width, height: width / aspectRatio)
        }
        return CGSize(width: width, height: width * 1.5)
    }

    @ViewBuilder
    private var macTitle: some View {
        if let logoUrl = displayedLogoUrl {
            PhoneDetailTitleLogo(
                url: logoUrl,
                title: title,
                textAlignment: .leading,
                logoHeight: SiloTheme.macHeroLogoHeight,
                leadingWidth: SiloTheme.macHeroLogoWidth,
                bottomAligned: true
            )
        } else {
            PhoneHeroTitle(title: title, textAlignment: .leading)
        }
    }
    #endif

    // MARK: - Artwork and title

    @ViewBuilder
    private var artwork: some View {
        switch artworkStyle {
        case .backdrop:
            if let url = resolvedArtworkURL {
                AsyncImageView(
                    url: url,
                    thumbhash: resolvedArtworkThumbhash,
                    contentMode: .fill,
                    fallbackUrl: fallbackArtworkUrl
                )
            } else {
                Color.siloSurface
            }
        case .cover(let aspectRatio, let placeholderSymbol):
            GeometryReader { geometry in
                PhoneDetailCoverArtwork(
                    url: resolvedArtworkURL,
                    thumbhash: resolvedArtworkThumbhash,
                    aspectRatio: aspectRatio,
                    placeholderSymbol: placeholderSymbol,
                    coverHeight: geometry.size.height * 0.68,
                    coverTopInset: nil,
                    fallbackUrl: resolvedFallbackArtworkURL
                )
            }
        }
    }

    /// Cover art always shows the cover; backdrop art falls back to the
    /// poster only when the title has no backdrop.
    private var resolvedArtworkURL: String? {
        if case .cover = artworkStyle { return nonEmpty(posterUrl) }
        return nonEmpty(backdropUrl) ?? nonEmpty(posterUrl)
    }

    /// The card seed's artwork for the slot `resolvedArtworkURL` fills.
    private var resolvedFallbackArtworkURL: String? {
        if case .cover = artworkStyle { return fallbackPosterUrl }
        return fallbackArtworkUrl
    }

    private var resolvedArtworkThumbhash: String? {
        if case .cover = artworkStyle { return posterThumbhash }
        return nonEmpty(backdropUrl) != nil ? backdropThumbhash : posterThumbhash
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return value
    }

    /// Logo art only while the profile shows title art on this device;
    /// otherwise the text title, exactly as for a title without a logo.
    private var displayedLogoUrl: String? {
        guard TitleArtPreferences.shared.showsTitleArt,
              let logoUrl, !logoUrl.isEmpty else { return nil }
        return logoUrl
    }

    @ViewBuilder
    private func titleBlock(textAlignment: TextAlignment, logoHeight: CGFloat) -> some View {
        if let logoUrl = displayedLogoUrl {
            PhoneDetailTitleLogo(
                url: logoUrl,
                title: title,
                textAlignment: textAlignment,
                logoHeight: logoHeight,
                bottomAligned: pane == .duoCanvas
            )
        } else {
            PhoneHeroTitle(title: title, textAlignment: textAlignment)
        }
    }

    // MARK: - Metadata

    @ViewBuilder
    private func metadataBlock(
        alignment: Alignment,
        textAlignment: TextAlignment,
        isCompact: Bool,
        includesPersonalRating: Bool = true
    ) -> some View {
        let stackAlignment: HorizontalAlignment = textAlignment == .leading ? .leading : .center
        let activePersonalRating = includesPersonalRating ? personalRating : nil
        let hasFacts = !metadataTokens.isEmpty || !ratingChips.isEmpty
        if hasFacts || !ratings.isEmpty || activePersonalRating != nil {
            // The rating line is a 44pt slot with its content centred; the
            // design sets it 4pt under the facts.
            VStack(alignment: stackAlignment, spacing: activePersonalRating == nil ? 10 : 4) {
                if hasFacts {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            metadataText(textAlignment: textAlignment)
                            ratingView
                        }
                        .frame(maxWidth: .infinity, alignment: alignment)

                        VStack(alignment: stackAlignment, spacing: 8) {
                            metadataText(textAlignment: textAlignment)
                            ratingView
                        }
                        .frame(maxWidth: .infinity, alignment: alignment)
                    }
                }
                if let activePersonalRating {
                    PhoneRatingLine(
                        ratings: ratings,
                        ratingSize: ratingSize,
                        ratingLimit: isCompact ? DisplayRating.phoneLimit : .max,
                        alignment: alignment,
                        slot: activePersonalRating
                    )
                } else if !ratings.isEmpty {
                    Group {
                        if isCompact {
                            PhoneRatingsRow(ratings: ratings, size: ratingSize)
                        } else {
                            RatingsRow(ratings: ratings, size: ratingSize, alignment: stackAlignment)
                        }
                    }
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(maxWidth: .infinity, alignment: alignment)
                }
            }
        }
    }

    private func metadataText(textAlignment: TextAlignment) -> some View {
        Text(metadataTokens.joined(separator: "  ·  "))
            .siloScaledFont(size: 14, weight: .medium, relativeTo: .subheadline)
            .foregroundStyle(Color.siloOnSurface.opacity(0.84))
            .multilineTextAlignment(textAlignment)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var ratingView: some View {
        // No view at all without chips: an empty stack would still take the
        // parent's spacing and push the metadata off centre.
        if !ratingChips.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(ratingChips.enumerated()), id: \.offset) { _, chip in
                    Text(chip)
                        .siloScaledFont(size: 11, weight: .heavy, relativeTo: .caption2)
                        .tracking(0.7)
                        .foregroundStyle(Color.siloOnSurface)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.siloOnSurface.opacity(0.55), lineWidth: 1)
                        )
                }
            }
        }
    }

    private var ratingChips: [String] {
        var chips = [ratingChip].compactMap { value in
            value.flatMap { $0.isEmpty ? nil : $0 }
        }
        if advisoryAgePreference.showsAdvisoryAge,
           let advisory = overlayData?.advisoryAgeBadgeLabel {
            chips.append(advisory)
        }
        return chips
    }

    private var metadataTokens: [String] {
        var values = factsLine.map { token -> String in
            switch token {
            case .text(let value): return value
            }
        }
        values.append(contentsOf: sourceTokens.filter { !values.contains($0) })
        return values
    }

    // MARK: - Editorial copy

    /// `width` is the overview's width when known before layout; see
    /// `PhoneDetailOverview.init`.
    @ViewBuilder
    private func overviewBlock(width: CGFloat = 0, textAlignment: TextAlignment = .leading) -> some View {
        if let overview, !overview.isEmpty {
            PhoneDetailOverview(
                text: overview,
                isExpanded: $showFullOverview,
                width: width,
                textAlignment: textAlignment
            )
        }
    }

    @ViewBuilder
    private func creditBlock(alignment: Alignment) -> some View {
        if let creditText, !creditText.isEmpty {
            Text(creditText)
                .siloScaledFont(size: 13, weight: .medium, relativeTo: .footnote)
                .foregroundStyle(Color.siloOnSurface.opacity(0.58))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .frame(maxWidth: .infinity, alignment: alignment)
        }
    }
}

// MARK: - Overview

/// The overview, cut to three lines until tapped. When the text runs past
/// three lines, the end of the last visible line fades out before a MORE pill,
/// as the App Store does, so the pill never sits on top of words. Truncation
/// is measured against an unclipped copy at the same width, so the pill shows
/// only when text is actually hidden, at any Dynamic Type size.
private struct PhoneDetailOverview: View {
    let text: String
    @Binding var isExpanded: Bool
    /// Centred under a centred title; the clipped last line still runs to
    /// the trailing edge, where the pill sits.
    let textAlignment: TextAlignment

    private static let collapsedLineLimit = 3
    private static let lineSpacing: CGFloat = 3
    private static let pillGap: CGFloat = 4

    @ScaledMetric(relativeTo: .subheadline) private var fadeWidth: CGFloat = 32
    @State private var collapsedHeight: CGFloat
    @State private var fullHeight: CGFloat
    @State private var pillWidth: CGFloat

    /// `width` is the width the overview will be laid out at, when known
    /// before layout. The sizes are then estimated from it, so the first
    /// layout already places the MORE pill and the fade; the measurements
    /// below only correct an estimate that is off. Zero measures as before.
    init(text: String, isExpanded: Binding<Bool>, width: CGFloat = 0, textAlignment: TextAlignment = .leading) {
        self.text = text
        _isExpanded = isExpanded
        self.textAlignment = textAlignment
        let estimate = OverviewMetrics.estimate(
            text: text,
            width: width,
            lineLimit: Self.collapsedLineLimit,
            lineSpacing: Self.lineSpacing
        )
        _collapsedHeight = State(initialValue: estimate?.collapsedHeight ?? 0)
        _fullHeight = State(initialValue: estimate?.fullHeight ?? 0)
        _pillWidth = State(initialValue: estimate?.pillWidth ?? 0)
    }

    var body: some View {
        styledText
            .lineLimit(isExpanded ? nil : Self.collapsedLineLimit)
            .frame(maxWidth: .infinity, alignment: frameAlignment)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                if abs(height - collapsedHeight) > 0.5 { collapsedHeight = height }
            }
            .background {
                styledText
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: frameAlignment)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        if abs(height - fullHeight) > 0.5 { fullHeight = height }
                    }
                    .hidden()
            }
            .mask { visibleTextMask }
            .overlay(alignment: .bottomTrailing) {
                if isTruncated {
                    morePill
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.size.width
                        } action: { width in
                            if abs(width - pillWidth) > 0.5 { pillWidth = width }
                        }
                        .frame(height: lastLineHeight)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: SiloTheme.normalDuration)) {
                    isExpanded.toggle()
                }
            }
    }

    private var styledText: some View {
        Text(text)
            .siloScaledFont(size: 15, relativeTo: .subheadline)
            .foregroundStyle(Color.siloOnSurface.opacity(0.80))
            .lineSpacing(Self.lineSpacing)
            .multilineTextAlignment(textAlignment)
    }

    private var frameAlignment: Alignment {
        textAlignment == .center ? .center : .leading
    }

    private var isTruncated: Bool {
        !isExpanded && fullHeight > collapsedHeight + 1
    }

    /// Height of one line of the collapsed text, without the spacing between lines.
    private var lastLineHeight: CGFloat {
        let lines = CGFloat(Self.collapsedLineLimit)
        return max((collapsedHeight - Self.lineSpacing * (lines - 1)) / lines, 0)
    }

    /// Opaque over the text, except for the end of the last line, which fades
    /// out and leaves clear space for the pill.
    @ViewBuilder
    private var visibleTextMask: some View {
        if isTruncated {
            VStack(spacing: 0) {
                Color.black
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: fadeWidth)
                    Color.clear
                        .frame(width: pillWidth + Self.pillGap)
                }
                .frame(height: lastLineHeight + Self.lineSpacing / 2)
            }
        } else {
            Color.black
        }
    }

    private var morePill: some View {
        Button {
            withAnimation(.easeInOut(duration: SiloTheme.normalDuration)) {
                isExpanded = true
            }
        } label: {
            Text(.detailOverviewMore)
                .siloScaledFont(size: 10, weight: .heavy, relativeTo: .caption2)
                .tracking(0.6)
                .foregroundStyle(Color.siloOnSurface)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.black.opacity(0.54)))
        }
        .buttonStyle(.plain)
    }
}

/// Estimates `PhoneDetailOverview`'s sizes before it is laid out, by setting
/// its text the way SwiftUI does.
@MainActor
private enum OverviewMetrics {
    struct Sizes {
        let collapsedHeight: CGFloat
        let fullHeight: CGFloat
        let pillWidth: CGFloat
    }

    /// Body evaluations re-create the overview; each text and width is set once.
    private static var cache: [String: Sizes] = [:]

    static func estimate(text: String, width: CGFloat, lineLimit: Int, lineSpacing: CGFloat) -> Sizes? {
        #if os(iOS)
        guard width > 0, !text.isEmpty else { return nil }
        let category = UIApplication.shared.preferredContentSizeCategory
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let bodySize = UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 15, compatibleWith: traits)
        let pillSize = UIFontMetrics(forTextStyle: .caption2).scaledValue(for: 10, compatibleWith: traits)
        let pillLabel = AppLanguage.string(.detailOverviewMore)
        let key = "\(width)|\(bodySize)|\(pillSize)|\(pillLabel)|\(text)"
        if let cached = cache[key] { return cached }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let body = NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: bodySize),
            .paragraphStyle: paragraph,
        ])
        let pill = NSAttributedString(string: pillLabel, attributes: [
            .font: UIFont.systemFont(ofSize: pillSize, weight: .heavy),
            .kern: 0.6,
        ])
        let scale = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.scale }.first ?? 3
        func pixels(_ value: CGFloat) -> CGFloat { (value * scale).rounded(.up) / scale }

        let full = height(of: body, width: width, lineLimit: 0)
        var collapsed = height(of: body, width: width, lineLimit: lineLimit)
        // Cut short, the text keeps the spacing after its last line, which
        // SwiftUI leaves out.
        if full > collapsed + 1 { collapsed -= lineSpacing }
        let sizes = Sizes(
            collapsedHeight: pixels(collapsed),
            fullHeight: pixels(full),
            pillWidth: pixels(pill.size().width) + 16
        )
        if cache.count > 64 { cache.removeAll() }
        cache[key] = sizes
        return sizes
        #else
        return nil
        #endif
    }

    #if os(iOS)
    /// The height of `text` set at `width` in at most `lineLimit` lines
    /// (zero for no limit).
    private static func height(of text: NSAttributedString, width: CGFloat, lineLimit: Int) -> CGFloat {
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.maximumNumberOfLines = lineLimit
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return layout.usedRect(for: container).height
    }
    #endif
}

// MARK: - Cover artwork

/// Fills the artwork slot with a soft, saturated wash of the cover, then
/// floats the sharp cover on it. `coverTopInset` pins the cover below the
/// top controls; nil centres it in the slot.
private struct PhoneDetailCoverArtwork: View {
    let url: String?
    let thumbhash: String?
    let aspectRatio: CGFloat
    let placeholderSymbol: String
    let coverHeight: CGFloat
    let coverTopInset: CGFloat?
    /// See `AsyncImageView.fallbackUrl`.
    var fallbackUrl: String? = nil
    /// Keeps the floating cover centered in the content column beside the
    /// iPhone Duo's status column while the ambient wash bleeds behind it.
    var statusColumnEdge: Edge.Set = .trailing
    var statusColumnWidth: CGFloat = 0

    var body: some View {
        ZStack(alignment: coverTopInset == nil ? .center : .top) {
            wash
            // Zero draws the wash alone.
            if coverHeight > 0 {
                cover
                    .padding(.top, coverTopInset ?? 0)
                    .padding(statusColumnEdge, statusColumnWidth)
            }
        }
    }

    @ViewBuilder
    private var wash: some View {
        if let url, !url.isEmpty {
            Color.clear
                .overlay {
                    AsyncImageView(
                        url: url,
                        thumbhash: thumbhash,
                        targetSize: CGSize(width: 420, height: 420),
                        contentMode: .fill,
                        fallbackUrl: fallbackUrl
                    )
                    .scaleEffect(1.25)
                    .saturation(1.2)
                    .blur(radius: 44, opaque: true)
                }
                .overlay(Color.black.opacity(0.26))
                .clipped()
        } else {
            Color.siloSurface
        }
    }

    private var cover: some View {
        let width = coverHeight * aspectRatio
        return AsyncImageView(
            url: url ?? "",
            thumbhash: thumbhash,
            targetSize: CGSize(width: width, height: coverHeight),
            contentMode: .fill,
            placeholderStyle: .artwork,
            placeholderSymbol: placeholderSymbol,
            fallbackUrl: fallbackUrl
        )
        .frame(width: width, height: coverHeight)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.5), radius: 26, x: 0, y: 16)
        .accessibilityHidden(true)
    }
}

// MARK: - Titles

/// A title's logo art, or its text title while the art is not on screen
/// after a failed load. A title can list a logo the server then has no
/// image for; the empty logo slot left such a page with no title at all.
///
/// The logo keeps loading through `AsyncImageView`, retries included, in the
/// same place behind the text, so a retry that succeeds swaps the logo in.
private struct PhoneDetailTitleLogo: View {
    let url: String
    let title: String
    let textAlignment: TextAlignment
    let logoHeight: CGFloat
    /// The slot's width when the title is leading-aligned.
    var leadingWidth: CGFloat = 430
    /// Bottom-aligns the logo in its slot. The open Duo landscape canvas and
    /// the Mac set it; other layouts keep their alignment.
    var bottomAligned: Bool = false

    /// The logo URL whose last load failed with nothing on screen.
    @State private var failedURL: String?
    /// The logo URL that has painted at least once in this view.
    @State private var shownURL: String?
    /// The logo slot's width, kept for the load behind the text.
    @State private var slotWidth: CGFloat = 0

    /// Logos the server reported missing this session, so reopening the
    /// title shows its text at once instead of after another failed request.
    @MainActor private static var missingURLs: Set<String> = []

    var body: some View {
        let isKnownMissing = Self.missingURLs.contains(url)
        let showsText = isKnownMissing || failedURL == url
        let bottom: Alignment = textAlignment == .leading ? .bottomLeading : .bottom
        let overlayAlignment: Alignment = bottomAligned ? bottom : (textAlignment == .leading ? .topLeading : .top)
        let imageAlignment: Alignment = bottomAligned ? bottom : .center
        Group {
            if showsText {
                PhoneHeroTitle(title: title, textAlignment: textAlignment)
                    // The text keeps the logo slot's height, so what
                    // follows it stays put when a load fails or a retry
                    // succeeds.
                    .frame(
                        minHeight: logoHeight,
                        alignment: textAlignment == .leading ? .bottomLeading : .bottom
                    )
            } else {
                Color.clear
                    .frame(maxWidth: textAlignment == .leading ? leadingWidth : .infinity)
                    .frame(height: logoHeight)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { slotWidth = $0 }
                    .accessibilityElement()
                    .accessibilityLabel(title)
            }
        }
        .overlay(alignment: overlayAlignment) {
            if !isKnownMissing {
                AsyncImageView(
                    url: url,
                    contentMode: .fit,
                    contentAlignment: imageAlignment,
                    placeholderStyle: .clear,
                    onImageLoaded: {
                        shownURL = url
                        failedURL = nil
                    },
                    onLoadFailed: { error in
                        // A smaller decode already painted stays up; marking
                        // its URL missing would hide it on the next redraw.
                        guard shownURL != url else { return }
                        if ArtworkRetryPolicy.isKnownMissing(error) {
                            Self.missingURLs.insert(url)
                        }
                        failedURL = url
                    }
                )
                // Over the slot it takes the slot's size; behind the text
                // it keeps the slot's last size, so its loads go on as before.
                .frame(width: showsText ? slotWidth : nil, height: showsText ? logoHeight : nil)
                .opacity(showsText ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct PhoneHeroTitle: View {
    let title: String
    let textAlignment: TextAlignment

    var body: some View {
        let parts = DetailHeroMetadata.splitTitle(title)
        VStack(spacing: 4) {
            Text(parts.primary)
                .siloScaledFont(size: 32, weight: .heavy, relativeTo: .largeTitle)
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(2)
                .multilineTextAlignment(textAlignment)
                .fixedSize(horizontal: false, vertical: true)
            if let subtitle = parts.subtitle {
                Text(subtitle.uppercased())
                    .siloScaledFont(size: 13, weight: .heavy, relativeTo: .footnote)
                    .tracking(1.2)
                    .foregroundStyle(Color.siloOnSurface.opacity(0.80))
                    .lineLimit(2)
                    .multilineTextAlignment(textAlignment)
            }
        }
        .frame(maxWidth: .infinity, alignment: textAlignment == .leading ? .leading : .center)
        // The title sits over fixed-height artwork with a two-line limit;
        // past AX1 a long title would truncate rather than read better.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// Rounds the top corners of the detail hero artwork to match the display or
/// sheet card, so pulling down past the top of the scroll view reveals a
/// rounded card edge instead of a square cut.
private struct DetailHeroTopCardClip: ViewModifier {
    #if os(iOS)
    @Environment(\.detailPageTopSafeArea) private var topSafeArea
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            // Resolve each top corner independently so asymmetric displays
            // (such as Closed iPhone Duo, which has a square hinge edge on one
            // side and a rounded corner on the other) keep the hinge edge flat.
            content.clipShape(
                ConcentricRectangle(
                    topLeadingCorner: .concentric,
                    topTrailingCorner: .concentric,
                    bottomLeadingCorner: .fixed(0),
                    bottomTrailingCorner: .fixed(0)
                )
            )
        } else {
            let radius: CGFloat = topSafeArea >= 44 ? 44 : 24
            content.clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: radius,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: radius,
                    style: .continuous
                )
            )
        }
        #else
        content.clipped()
        #endif
    }
}

#endif
