#if !os(tvOS)
import SwiftUI

/// The scrolling body of a title detail page. Usually one column:
/// the hero, then the sections below it. A wide, short page (see
/// `PhoneDetailHeroLayout.usesSplitLayout`) instead spreads the artwork
/// across the whole window, holds the title and actions still in a glass
/// sidebar over its leading side, and scrolls the sections beside it. The
/// sections start low enough to leave the top of the artwork clear, but
/// high enough to show all of a section marked with `splitPaneLeadEnd()`,
/// and the artwork blurs and darkens behind them as they scroll up.
///
/// Place it in a `PhoneDetailPageSurface` that keeps the side safe area: the
/// split reads those insets, and the single column extends back under them.
struct PhoneDetailPageLayout<Column: View, PaneArtwork: View, PaneSidebar: View, PaneContent: View, DuoLandscape: View>: View {
    let scrollState: PhoneDetailScrollState
    /// The single-column page.
    @ViewBuilder let column: () -> Column
    /// The artwork spread behind the split page and Duo landscape canvas.
    @ViewBuilder let paneArtwork: () -> PaneArtwork
    /// The title, facts, actions, and playback selectors for the sidebar.
    @ViewBuilder let paneSidebar: () -> PaneSidebar
    /// Everything else, for the content pane beside the sidebar.
    @ViewBuilder let paneContent: () -> PaneContent
    /// Full-bleed cinema canvas for flat Open iPhone Duo landscape, paired
    /// with iOS 27.1's native trailing vertical action rail.
    @ViewBuilder let duoLandscape: () -> DuoLandscape

    /// The page's size and side insets. A single column reads only the
    /// insets, so while neither the old nor the new size could split, a
    /// change of size alone is not stored: the safe area and frame settle
    /// over several passes as the detail is presented, and each store would
    /// rebuild the whole page.
    @State private var page = PageGeometry()
    #if os(iOS)
    @State private var activeFold: ActiveFoldDivision?
    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    #endif
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        Group {
            #if os(iOS)
            if let activeFold, activeFold.orientation == .horizontal {
                tabletopSplit(activeFold)
            } else if usesDuoLandscapeCanvas {
                duoLandscapePage
            } else if PhoneDetailHeroLayout.usesSplitLayout(pageSize: page.size, verticalSizeClass: verticalSizeClass) {
                split
            } else {
                singleColumn
            }
            #else
            if PhoneDetailHeroLayout.usesSplitLayout(pageSize: page.size, verticalSizeClass: verticalSizeClass) {
                split
            } else {
                singleColumn
            }
            #endif
        }
        .onGeometryChange(for: PageGeometry.self) { proxy in
            PageGeometry(
                size: proxy.size,
                leadingInset: proxy.safeAreaInsets.leading,
                trailingInset: proxy.safeAreaInsets.trailing
            )
        } action: { geometry in
            if Self.couldSplit(page.size) || Self.couldSplit(geometry.size)
                || geometry.leadingInset != page.leadingInset || geometry.trailingInset != page.trailingInset {
                page = geometry
            }
        }
        #if os(iOS)
        .onGeometryChange(for: ActiveFoldDivision?.self) { proxy in
            ActiveFoldDivision.from(proxy)
        } action: { fold in
            if fold != activeFold {
                activeFold = fold
            }
        }
        #endif
    }

    /// Whether a page this size splits in any size class.
    private static func couldSplit(_ size: CGSize) -> Bool {
        PhoneDetailHeroLayout.usesSplitLayout(pageSize: size, verticalSizeClass: .regular)
    }

    private var singleColumn: some View {
        ScrollView(.vertical, showsIndicators: false) {
            column()
        }
        #if os(macOS)
        // The Mac surface keeps its leading inset to stay clear of the sidebar.
        .ignoresSafeArea(edges: .top)
        #else
        // Beside the iPhone Duo's status column the page keeps clear of it,
        // and only the hero artwork reaches underneath (see PhoneDetailHero).
        .ignoresSafeArea(edges: statusColumn == nil ? [.top, .horizontal] : .top)
        .scrollClipDisabled(statusColumn != nil)
        .environment(\.statusColumn, statusColumn)
        .environment(\.detailUsesCenteredColumn, PhoneDetailHeroLayout.usesCenteredColumn(
            isPhoneIdiom: PhoneDetailHeroLayout.isPhoneIdiom,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        ))
        #endif
        .coordinateSpace(name: PhoneDetailScrollCoordinateSpace.name)
        .detailScrollDismissal()
        .phoneDetailScrollTracking(scrollState)
    }

    #if os(iOS)
    private var statusColumn: StatusColumnLayout? {
        StatusColumnLayout(safeArea: EdgeInsets(
            top: 0,
            leading: page.leadingInset,
            bottom: 0,
            trailing: page.trailingInset
        ))
    }

    private var hasVerticalEdgeBar: Bool {
        verticalToolbarEdge != nil || statusColumn != nil
    }

    private var usesDuoLandscapeCanvas: Bool {
        DuoLandscape.self != EmptyView.self
            && PhoneDetailHeroLayout.usesDuoLandscapeCanvas(
                isPhoneIdiom: PhoneDetailHeroLayout.isPhoneIdiom,
                pageSize: page.size,
                verticalSizeClass: verticalSizeClass,
                hasVerticalEdgeBar: hasVerticalEdgeBar,
                activeFold: activeFold
            )
    }

    private var duoLandscapePage: some View {
        PhoneDetailDuoLandscapePage(
            page: page,
            scrollState: scrollState,
            paneArtwork: paneArtwork,
            content: duoLandscape
        )
        .environment(\.statusColumn, statusColumn)
        .environment(\.detailUsesDuoLandscapeCanvas, true)
    }
    #endif

    private var split: some View {
        #if os(iOS)
        PhoneDetailSplitPage(
            page: page,
            activeVerticalFold: activeFold?.orientation == .vertical ? activeFold : nil,
            usesNativeVerticalBar: hasVerticalEdgeBar,
            paneArtwork: paneArtwork,
            paneSidebar: paneSidebar,
            paneContent: paneContent
        )
        #else
        PhoneDetailSplitPage(
            page: page,
            paneArtwork: paneArtwork,
            paneSidebar: paneSidebar,
            paneContent: paneContent
        )
        #endif
    }

    #if os(iOS)
    /// Half-folded Tabletop detail layout: hero artwork fills the upper pane
    /// cleanly above the horizontal hinge, while interactive actions, metadata,
    /// overview, episodes, and credits scroll in the lower pane below the hinge.
    private func tabletopSplit(_ fold: ActiveFoldDivision) -> some View {
        let topHeight = max(0, (fold.frame.minY - ActiveFoldDivision.clearance).rounded(.down))
        let hingeGap = (fold.frame.height + ActiveFoldDivision.clearance * 2).rounded(.up)
        return VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                paneArtwork()
                    .frame(maxWidth: .infinity)
                    .frame(height: topHeight)
                    .clipped()
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.65)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity)
            .frame(height: topHeight)

            Color.clear
                .frame(height: hingeGap)
                .accessibilityHidden(true)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    paneSidebar()
                        .padding(.horizontal, SiloTheme.safePadding)
                    paneContent()
                }
                .padding(.top, SiloTheme.padding)
                .padding(.bottom, 40)
            }
            .coordinateSpace(name: PhoneDetailScrollCoordinateSpace.name)
            .detailScrollDismissal()
            .phoneDetailScrollTracking(scrollState)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(edges: .top)
    }
    #endif
}

extension PhoneDetailPageLayout where DuoLandscape == EmptyView {
    init(
        scrollState: PhoneDetailScrollState,
        @ViewBuilder column: @escaping () -> Column,
        @ViewBuilder paneArtwork: @escaping () -> PaneArtwork,
        @ViewBuilder paneSidebar: @escaping () -> PaneSidebar,
        @ViewBuilder paneContent: @escaping () -> PaneContent
    ) {
        self.scrollState = scrollState
        self.column = column
        self.paneArtwork = paneArtwork
        self.paneSidebar = paneSidebar
        self.paneContent = paneContent
        self.duoLandscape = { EmptyView() }
    }
}

#if os(iOS)
/// An active physical hinge division crossing a detail view, in the view's
/// local coordinate space. Ensures split panes (Book) and tabletop hero/actions
/// (Tabletop) stay completely clear of the fold crease even when window
/// dimensions stay identical.
struct ActiveFoldDivision: Equatable {
    enum Orientation: Equatable {
        case vertical
        case horizontal
    }

    let orientation: Orientation
    let frame: CGRect

    static let clearance: CGFloat = 12
    static let minimumPaneDimension: CGFloat = 200

    init?(containerSize: CGSize, foldFrame: CGRect, isActive: Bool) {
        guard isActive, containerSize.width > 0, containerSize.height > 0 else { return nil }
        if foldFrame.height > foldFrame.width,
           foldFrame.minY <= 1, foldFrame.maxY >= containerSize.height - 1 {
            let leadingSpace = foldFrame.minX - Self.clearance
            let trailingSpace = containerSize.width - foldFrame.maxX - Self.clearance
            guard leadingSpace >= Self.minimumPaneDimension,
                  trailingSpace >= Self.minimumPaneDimension else { return nil }
            self.orientation = .vertical
            self.frame = foldFrame
        } else if foldFrame.width > foldFrame.height,
                  foldFrame.minX <= 1, foldFrame.maxX >= containerSize.width - 1 {
            let topSpace = foldFrame.minY - Self.clearance
            let bottomSpace = containerSize.height - foldFrame.maxY - Self.clearance
            guard topSpace >= Self.minimumPaneDimension,
                  bottomSpace >= Self.minimumPaneDimension else { return nil }
            self.orientation = .horizontal
            self.frame = foldFrame
        } else {
            return nil
        }
    }

    func bookSidebarWidth(defaultWidth: CGFloat, margin: CGFloat) -> CGFloat {
        let maxClearWidth = (frame.minX - margin * 2 - Self.clearance).rounded(.down)
        return max(0, min(defaultWidth, maxClearWidth))
    }

    func bookFoldGap(sidebarWidth: CGFloat, margin: CGFloat) -> CGFloat {
        let sidebarOuterMaxX = sidebarWidth + margin * 2
        return max(0, (frame.maxX + Self.clearance - sidebarOuterMaxX).rounded(.up))
    }

    static func from(_ proxy: GeometryProxy) -> ActiveFoldDivision? {
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            return proxy.reservedRegions(kind: .division).lazy.compactMap { region in
                ActiveFoldDivision(
                    containerSize: proxy.size,
                    foldFrame: region.frame,
                    isActive: region.isActive
                )
            }.first
        }
        #endif
        return nil
    }
}

/// Shared fold-aware split chrome decision used by both `PhoneDetailPageLayout`
/// and `ItemDetailView` so tabletop folds disable split sidebar chrome, flat
/// Open iPhone Duo landscape switches to the full-bleed cinema canvas paired
/// with iOS 27.1's native trailing vertical bar, and book folds propagate the
/// exact narrowed sidebar width while keeping Duo navigation on the vertical bar.
struct PhoneDetailSplitChromeMetrics: Equatable {
    let isSplitSidebar: Bool
    let sidebarWidth: CGFloat
    let isDuoLandscapeCanvas: Bool
    let usesNativeVerticalBar: Bool

    /// Only non-vertical-bar splits (such as iPad landscape) pair floating
    /// Close and Remote inside the top of the leading glass sidebar.
    var pairsTrailingInSplitSidebar: Bool {
        isSplitSidebar && !usesNativeVerticalBar
    }

    static func resolve(
        pageSize: CGSize,
        verticalSizeClass: UserInterfaceSizeClass?,
        activeFold: ActiveFoldDivision?,
        isPhoneIdiom: Bool = PhoneDetailHeroLayout.isPhoneIdiom,
        hasVerticalEdgeBar: Bool = false
    ) -> PhoneDetailSplitChromeMetrics {
        if activeFold?.orientation == .horizontal {
            return PhoneDetailSplitChromeMetrics(
                isSplitSidebar: false,
                sidebarWidth: 0,
                isDuoLandscapeCanvas: false,
                usesNativeVerticalBar: hasVerticalEdgeBar
            )
        }
        if PhoneDetailHeroLayout.usesDuoLandscapeCanvas(
            isPhoneIdiom: isPhoneIdiom,
            pageSize: pageSize,
            verticalSizeClass: verticalSizeClass,
            hasVerticalEdgeBar: hasVerticalEdgeBar,
            activeFold: activeFold
        ) {
            return PhoneDetailSplitChromeMetrics(
                isSplitSidebar: false,
                sidebarWidth: 0,
                isDuoLandscapeCanvas: true,
                usesNativeVerticalBar: true
            )
        }
        guard PhoneDetailHeroLayout.usesSplitLayout(
            pageSize: pageSize,
            verticalSizeClass: verticalSizeClass
        ) else {
            return PhoneDetailSplitChromeMetrics(
                isSplitSidebar: false,
                sidebarWidth: 0,
                isDuoLandscapeCanvas: false,
                usesNativeVerticalBar: hasVerticalEdgeBar
            )
        }
        let defaultWidth = PhoneDetailHeroLayout.splitSidebarWidth(forPageWidth: pageSize.width)
        let resolvedWidth: CGFloat
        if let activeFold, activeFold.orientation == .vertical {
            resolvedWidth = activeFold.bookSidebarWidth(
                defaultWidth: defaultWidth,
                margin: PhoneDetailHeroLayout.splitSidebarMargin
            )
        } else {
            resolvedWidth = defaultWidth
        }
        return PhoneDetailSplitChromeMetrics(
            isSplitSidebar: true,
            sidebarWidth: resolvedWidth,
            isDuoLandscapeCanvas: false,
            usesNativeVerticalBar: hasVerticalEdgeBar
        )
    }
}
#endif

/// The page every iPhone, iPad and Mac title detail draws, for movies, series
/// and audiobooks alike: the artwork surface, `PhoneDetailPageLayout`'s
/// single column or split page, and the sections below the hero added after
/// the first frame (`PhoneDetailBelowFold`). Each page supplies its hero (or
/// one part of it on a split page), what its split sidebar adds under the
/// hero, what its split content pane adds under the overview, and its
/// sections.
struct PhoneDetailPage<Hero: View, SidebarExtras: View, BelowOverview: View, BelowFold: View>: View {
    let backdropURL: String?
    let backdropThumbhash: String?
    let enablesArtworkGlass: Bool
    /// Drawn on the surface while `backdropURL` loads, such as a card seed's.
    var fallbackBackdropURL: String? = nil
    let scrollState: PhoneDetailScrollState
    /// The hero; on a split page, the part named.
    @ViewBuilder let hero: (PhoneDetailHeroPane?) -> Hero
    /// Under the hero in a split page's sidebar, such as playback selectors.
    @ViewBuilder let sidebarExtras: () -> SidebarExtras
    /// Under the overview in a split page's content pane. In a single column
    /// the hero draws it.
    @ViewBuilder let belowOverview: () -> BelowOverview
    @ViewBuilder let belowFold: () -> BelowFold

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        PhoneDetailPageSurface(
            backdropURL: backdropURL,
            backdropThumbhash: backdropThumbhash,
            enablesArtworkGlass: enablesArtworkGlass,
            keepsSideSafeArea: true,
            fallbackBackdropURL: fallbackBackdropURL
        ) {
            PhoneDetailPageLayout(scrollState: scrollState) {
                PhoneDetailDuoPoseReader { pose in
                    VStack(alignment: .leading, spacing: (horizontalSizeClass == .regular || pose != .other) ? 16 : 32) {
                        hero(nil)
                        PhoneDetailBelowFold { belowFold() }
                    }
                    .padding(.bottom, 40)
                }
            } paneArtwork: {
                hero(.artwork)
            } paneSidebar: {
                VStack(spacing: 16) {
                    hero(.sidebar)
                    sidebarExtras()
                }
            } paneContent: {
                VStack(alignment: .leading, spacing: 32) {
                    VStack(spacing: 14) {
                        hero(.overview)
                        belowOverview()
                    }
                    .padding(.horizontal, SiloTheme.safePadding)
                    belowFold()
                }
                .padding(.bottom, 40)
            } duoLandscape: {
                VStack(alignment: .leading, spacing: 14) {
                    hero(.duoCanvas)
                        .padding(.horizontal, SiloTheme.safePadding)
                    belowFold()
                }
                .padding(.bottom, 40)
            }
        }
    }
}

/// Which iPhone Duo pose a single-column detail page is in, read from the
/// environment `PhoneDetailPageLayout` sets inside its column. A page's own
/// view sits outside that column, so the parts that move with the pose read
/// it here, where they are placed.
enum PhoneDetailDuoPose: Equatable {
    /// The folded iPhone Duo, beside the status column.
    case folded
    /// The open iPhone Duo in portrait (`detailUsesCenteredColumn`).
    case openPortrait
    /// Every other window, and any split page.
    case other
}

struct PhoneDetailDuoPoseReader<Content: View>: View {
    @ViewBuilder let content: (PhoneDetailDuoPose) -> Content
    @Environment(\.detailUsesCenteredColumn) private var usesCenteredColumn
    #if os(iOS)
    @Environment(\.statusColumn) private var statusColumn
    #endif

    var body: some View {
        content(pose)
    }

    private var pose: PhoneDetailDuoPose {
        #if os(iOS)
        if statusColumn != nil { return .folded }
        #endif
        return usesCenteredColumn ? .openPortrait : .other
    }
}

/// `PhoneDetailPageLayout`'s split page. Its own view, so the top safe area
/// it reads does not rebuild a single-column page as the area settles.
private struct PhoneDetailSplitPage<PaneArtwork: View, PaneSidebar: View, PaneContent: View>: View {
    let page: PageGeometry
    #if os(iOS)
    let activeVerticalFold: ActiveFoldDivision?
    let usesNativeVerticalBar: Bool
    #endif
    let paneArtwork: () -> PaneArtwork
    let paneSidebar: () -> PaneSidebar
    let paneContent: () -> PaneContent

    @State private var contentScroll = ContentPaneScroll()
    @State private var leadEnd: CGFloat?
    @State private var sidebarOwnsCover = false
    /// The sidebar panel's height, read only where `centersSidebar`.
    @State private var sidebarHeight: CGFloat = 0
    @Environment(\.detailPageTopSafeArea) private var topSafeArea

    /// Clears the floating Close and Remote buttons inside the top of the
    /// sidebar when they sit there (iPad). When Duo's native vertical bar
    /// holds navigation, the sidebar opens cleanly near the top.
    private var resolvedSidebarTopInset: CGFloat {
        #if os(iOS)
        if usesNativeVerticalBar { return 20 }
        #endif
        return Self.sidebarTopInset
    }

    /// Clears the floating Close and Remote buttons inside the top of the
    /// sidebar so the title logo never overlaps them on short or scrolled panes.
    static var sidebarTopInset: CGFloat {
        PhoneDetailHeroLayout.splitSidebarButtonInset + SiloTheme.topBarIconHitSize + 8
    }
    /// Clears the floating Close and Remote buttons on the right content pane.
    static var contentPaneTopInset: CGFloat { 9 + SiloTheme.topBarIconHitSize + 12 }
    /// Room left below the lead section when it pulls the sections up.
    static var contentPaneBottomInset: CGFloat { 20 }
    static var sidebarBottomInset: CGFloat { 20 }

    /// The open iPhone Duo, the one iPhone whose detail splits, has a short
    /// sidebar holding little more than the title and actions. Centred down
    /// the panel they no longer leave its lower part empty. iPad sidebars
    /// keep their content at the top, where taller windows leave it.
    static var centersSidebar: Bool {
        PhoneDetailHeroLayout.isPhoneIdiom
    }

    var body: some View {
        let artworkHeight = page.artworkHeight
        // The sections begin where the artwork starts fading out, or higher
        // when the marked lead section would otherwise end below the window.
        // When the sidebar itself holds the cover (audiobooks), the right pane
        // starts cleanly at the top so Chapters and synopsis show immediately.
        let fadeTop = artworkHeight * 0.66
        let leadTop = leadEnd.map { page.size.height - Self.contentPaneBottomInset - $0 } ?? fadeTop
        let paneTop = (topSafeArea + Self.contentPaneTopInset).rounded(.up)
        let coverContentTop = max(
            (topSafeArea + PhoneDetailHeroLayout.splitSidebarMargin + 10).rounded(.up),
            paneTop
        )
        // Align to whole points so the top padding moves by whole pixels at
        // every display scale instead of oscillating against subpixel-rounded
        // coordinate-space measurements from `splitPaneLeadEnd()`.
        let contentTop = sidebarOwnsCover
            ? coverContentTop
            : max(paneTop, min(fadeTop, leadTop).rounded(.down))
        let resolvedSidebarWidth: CGFloat = {
            #if os(iOS)
            if let activeVerticalFold {
                return activeVerticalFold.bookSidebarWidth(
                    defaultWidth: page.sidebarWidth,
                    margin: PhoneDetailHeroLayout.splitSidebarMargin
                )
            }
            #endif
            return page.sidebarWidth
        }()
        let bookGap: CGFloat = {
            #if os(iOS)
            if let activeVerticalFold {
                return activeVerticalFold.bookFoldGap(
                    sidebarWidth: resolvedSidebarWidth,
                    margin: PhoneDetailHeroLayout.splitSidebarMargin
                )
            }
            #endif
            return 0
        }()
        return HStack(alignment: .top, spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                paneSidebar()
                    .padding(.horizontal, 18)
                    .frame(
                        minHeight: Self.centersSidebar
                            ? max(sidebarHeight - resolvedSidebarTopInset - Self.sidebarBottomInset, 0)
                            : nil
                    )
                    // Clears Close + Remote inside the top corners of the sidebar on iPad.
                    .padding(.top, resolvedSidebarTopInset)
                    .padding(.bottom, Self.sidebarBottomInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                guard Self.centersSidebar, abs(height - sidebarHeight) >= 1 else { return }
                sidebarHeight = height
            }
            .onPreferenceChange(SplitSidebarOwnsCoverKey.self) { sidebarOwnsCover = $0 }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: resolvedSidebarWidth)
            .modifier(SplitSidebarGlassSurface())
            .padding(.horizontal, PhoneDetailHeroLayout.splitSidebarMargin)
            .padding(.bottom, PhoneDetailHeroLayout.splitSidebarMargin)
            .padding(.top, topSafeArea + PhoneDetailHeroLayout.splitSidebarMargin)

            if bookGap > 0 {
                Color.clear
                    .frame(width: bookGap)
                    .accessibilityHidden(true)
            }

            ScrollView(.vertical, showsIndicators: false) {
                paneContent()
                    .coordinateSpace(name: SplitPaneLeadEndKey.space)
                    .padding(.top, contentTop)
            }
            .onPreferenceChange(SplitPaneLeadEndKey.self) { end in
                guard let end, end.isFinite else {
                    if leadEnd != nil { leadEnd = nil }
                    return
                }
                if let current = leadEnd, abs(end - current) < 1 { return }
                leadEnd = end
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, offset in
                contentScroll.update(offset: offset, fadeDistance: contentTop)
            }
            // Unclipped, so the rails inside draw past the pane too; text
            // keeps to the pane's padding.
            .scrollClipDisabled()
            .detailScrollDismissal()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // Rails stop at the sidebar but run on under the status column
            // to the window's trailing edge.
            .mask(alignment: .leading) {
                Rectangle().padding(.trailing, -page.trailingInset)
            }
        }
        // Wider than the page, so it sits in the background where it can't
        // widen the layout.
        .background(alignment: .topLeading) {
            SplitPageArtwork(
                scroll: contentScroll,
                size: CGSize(width: page.windowWidth, height: artworkHeight),
                shift: page.artworkShift,
                contentStart: contentTop / max(artworkHeight, 1),
                artwork: paneArtwork
            )
            // Between the floating buttons and the sections, where a book
            // cover stays whole instead of running under the text.
            .environment(\.detailSplitCoverSlot, paneTop...max(paneTop, contentTop - 24))
            .offset(x: -page.leadingInset)
        }
    }
}

#if os(iOS)
/// Flat Open iPhone Duo landscape detail page: deep cinema stage leaving the
/// upper ~40% of widescreen artwork open above a lower-anchored hero while
/// episodes or cast peek at the bottom edge, paired with iOS 27.1's native
/// trailing vertical sidebar.
private struct PhoneDetailDuoLandscapePage<PaneArtwork: View, Content: View>: View {
    let page: PageGeometry
    let scrollState: PhoneDetailScrollState
    let paneArtwork: () -> PaneArtwork
    let content: () -> Content

    @State private var contentScroll = ContentPaneScroll()
    @State private var sidebarOwnsCover = false
    @Environment(\.detailPageTopSafeArea) private var topSafeArea

    private static var leadingGutter: CGFloat { 10 }

    var body: some View {
        let artworkHeight = max(
            min(page.windowWidth * 9 / 16, page.size.height * 0.92),
            page.size.height * 0.80
        )
        let deepStageTop = max(
            topSafeArea + 28,
            (page.size.height * 0.36).rounded(.down)
        )
        let coverTop = max(topSafeArea + 28, 36)
        let contentTop = sidebarOwnsCover ? coverTop : deepStageTop

        ScrollView(.vertical, showsIndicators: false) {
            content()
                .padding(.top, contentTop)
                .padding(.leading, Self.leadingGutter)
        }
        .environment(\.duoDetailScrollState, scrollState)
        .onPreferenceChange(SplitSidebarOwnsCoverKey.self) { sidebarOwnsCover = $0 }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top
        } action: { _, offset in
            contentScroll.update(offset: offset, fadeDistance: max(contentTop + 120, 240))
        }
        .coordinateSpace(name: PhoneDetailScrollCoordinateSpace.name)
        .scrollClipDisabled()
        .detailScrollDismissal()
        .phoneDetailScrollTracking(scrollState, updatesHeroScrolledPast: false)
        .onDisappear { scrollState.setHeroScrolledPast(false) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Rails keep clear of the leading edge while bleeding softly underneath
        // the translucent trailing vertical bar.
        .mask(alignment: .leading) {
            Rectangle().padding(.trailing, -page.trailingInset)
        }
        .background(alignment: .topLeading) {
            DuoLandscapeArtwork(
                scroll: contentScroll,
                size: CGSize(width: page.windowWidth, height: artworkHeight),
                isCoverWash: sidebarOwnsCover,
                artwork: paneArtwork
            )
            .offset(x: -page.leadingInset)
        }
    }
}

/// Full-bleed widescreen backdrop behind `PhoneDetailDuoLandscapePage` with a
/// lower-focused protective scrim so the upper backdrop stays open and bright
/// while hero typography and peeking lower rails stay readable.
private struct DuoLandscapeArtwork<Artwork: View>: View {
    let scroll: ContentPaneScroll
    let size: CGSize
    let isCoverWash: Bool
    let artwork: () -> Artwork

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let progress = scroll.progress
        artwork()
            .frame(width: size.width, height: size.height)
            .clipped()
            .overlay {
                if !isCoverWash {
                    // Gentle leading scrim protects the left-aligned title and
                    // synopsis without darkening the upper backdrop sky/faces.
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.46), location: 0),
                            .init(color: .black.opacity(0.20), location: 0.36),
                            .init(color: .clear, location: 0.62),
                            .init(color: .black.opacity(0.14), location: 1),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black.opacity(0.35), location: 0.28),
                                .init(color: .black, location: 0.56),
                                .init(color: .black, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
            }
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.10), location: 0),
                        .init(color: .clear, location: 0.24),
                        .init(color: .black.opacity(0.10), location: 0.42),
                        .init(color: .black.opacity(0.64), location: 0.62),
                        .init(color: .black.opacity(0.92), location: 0.80),
                        .init(color: .black, location: 0.94),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .blur(radius: reduceTransparency ? 0 : 28 * progress)
            .overlay(Color.black.opacity((reduceTransparency ? 0.72 : 0.48) * progress))
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.78),
                        .init(color: .black.opacity(0.55), location: 0.90),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
#endif

/// Clips and applies Liquid Glass to the split detail sidebar with corners
/// concentric to the display bezel on iOS 26+ (so the outer edge gap stays
/// equidistant around both straight edges and curved corners on iPhone Duo),
/// keeping the 32pt fallback on iPad and earlier OS releases.
private struct SplitSidebarGlassSurface: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            let shape = ConcentricRectangle(
                corners: .concentric(minimum: .fixed(PhoneDetailHeroLayout.splitSidebarMinimumCornerRadius)),
                isUniform: true
            )
            content
                .clipShape(shape)
                .siloGlass(in: shape, tint: .black.opacity(0.32))
        } else {
            let shape = RoundedRectangle(
                cornerRadius: PhoneDetailHeroLayout.splitSidebarCornerRadius,
                style: .continuous
            )
            content
                .clipShape(shape)
                .siloGlass(in: shape, tint: .black.opacity(0.32))
        }
        #else
        let shape = RoundedRectangle(
            cornerRadius: PhoneDetailHeroLayout.splitSidebarMinimumCornerRadius,
            style: .continuous
        )
        content
            .clipShape(shape)
            .siloGlass(in: shape, tint: .black.opacity(0.32))
        #endif
    }
}

/// How far the content pane has scrolled over the artwork, from 0 at rest to
/// 1 once the sections cover where they started. Only `SplitPageArtwork`
/// reads it, so scrolling redraws the artwork's effects and nothing else.
@Observable
@MainActor
private final class ContentPaneScroll {
    private(set) var progress: CGFloat = 0

    func update(offset: CGFloat, fadeDistance: CGFloat) {
        let progress = min(max(offset / max(fadeDistance, 1), 0), 1)
        // Small steps are invisible; the endpoints always land exactly.
        guard progress != self.progress,
              abs(progress - self.progress) >= 0.01 || progress == 0 || progress == 1 else { return }
        self.progress = progress
    }
}

/// The split page's artwork, faded into the page surface at its lower edge,
/// and blurred and darkened as the content pane scrolls over it so the
/// sections stay readable.
private struct SplitPageArtwork<Artwork: View>: View {
    let scroll: ContentPaneScroll
    let size: CGSize
    /// How far right of the window's center the artwork's center sits.
    let shift: CGFloat
    /// Where the sections start, as a fraction of the artwork's height.
    let contentStart: CGFloat
    let artwork: () -> Artwork

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// The artwork is a cover that ends above the sections (see
    /// `detailSplitCoverSlot`), which the lower shade must not darken.
    @State private var hasCoverAboveSections = false

    var body: some View {
        let progress = scroll.progress
        // The lower shade reaches full strength just above the sections, or
        // just below where they start when a cover ends above them.
        let shadeStart = hasCoverAboveSections ? contentStart : max(contentStart - 0.26, 0.05)
        let shadeFull = hasCoverAboveSections
            ? min(contentStart + 0.06, 1)
            : max(contentStart - 0.04, shadeStart + 0.01)
        artwork()
            .onPreferenceChange(SplitCoverAboveSectionsKey.self) { hasCoverAboveSections = $0 }
            .frame(width: size.width, height: size.height)
            .clipped()
            // Shifted right, the artwork leaves the window's leading edge
            // bare; it fades in from there, behind the sidebar.
            .mask {
                LinearGradient(
                    colors: [.clear, .black],
                    startPoint: .leading,
                    endPoint: UnitPoint(x: shift / size.width, y: 0.5)
                )
            }
            .padding(.leading, shift)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .clipped()
            .overlay {
                // Darkens the top for the time, connection status, and
                // floating buttons, and the part from just above the sections
                // down, so both read over bright artwork.
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.3), location: 0),
                        .init(color: .clear, location: min(0.3, shadeStart)),
                        .init(color: .clear, location: shadeStart),
                        .init(color: .black.opacity(0.62), location: shadeFull),
                        .init(color: .black.opacity(0.8), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .blur(radius: reduceTransparency ? 0 : 28 * progress)
            .overlay(Color.black.opacity((reduceTransparency ? 0.7 : 0.45) * progress))
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.6),
                        .init(color: .black.opacity(0.55), location: 0.8),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The sections under a single-column detail page's hero. Those still
/// below the window when the page first lays out join it once that first
/// frame is committed, so the frame that opens the page builds and lays out
/// only what it shows. Sections that would show in it, under a short hero,
/// are added before it commits instead, so nothing appears late on screen.
/// The Mac builds them at once, and so does an iPhone or iPad running
/// VoiceOver or Switch Control, whose users reach sections by navigating
/// rather than by scrolling them into view.
struct PhoneDetailBelowFold<Content: View>: View {
    @ViewBuilder let content: () -> Content

    #if os(iOS)
    @State private var isShown = UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
    #else
    private let isShown = true
    #endif

    var body: some View {
        if isShown {
            content()
        } else {
            #if os(iOS)
            Color.clear
                .frame(height: 0)
                .onGeometryChange(for: Bool.self) { proxy in
                    // Where the scroll view's visible area is, seen from here.
                    guard let visible = proxy.bounds(of: .scrollView(axis: .vertical)) else { return true }
                    return visible.minY <= 0 && visible.maxY > 0
                } action: { isOnScreen in
                    if isOnScreen { isShown = true }
                }
                // Follows the commits of the scene this page is in.
                .background(DetailFrameCommitAnchor { isShown = true })
            #endif
        }
    }
}

#if os(iOS)
/// Asks `DetailFrameCommit` to run `action` after the first frame it is in
/// commits, in the window scene it was added to, and withdraws the request
/// if it leaves first.
private struct DetailFrameCommitAnchor: UIViewRepresentable {
    let action: () -> Void

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.action = action
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        view.action = action
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: ()) {
        view.withdraw()
    }

    final class AnchorView: UIView {
        var action: (() -> Void)?
        private var request: DetailFrameCommit.Request?
        private var didRequest = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // Once per marker: a marker that moves windows has already been
            // shown or will be by the request's fallback.
            guard let window, !didRequest else { return }
            didRequest = true
            request = DetailFrameCommit.afterNextCommit(in: window.windowScene) { [weak self] in
                self?.request = nil
                self?.action?()
            }
        }

        func withdraw() {
            if let request { DetailFrameCommit.cancel(request) }
            request = nil
        }
    }
}

/// Runs work once the frame being built has gone to the screen.
///
/// Each window scene gets its own `UIUpdateLink`, released when the scene
/// goes to the background or disconnects; anything still waiting on it then
/// runs at once. Every request also runs after `fallback` if no commit has
/// run it by then, so a scene that stops committing cannot hold work back.
/// A request runs at most once, and a cancelled one never; so the waiting
/// work never outgrows the requests made in the last `fallback`.
@MainActor
enum DetailFrameCommit {
    struct Request: Hashable {
        fileprivate let id: UUID
    }

    static var fallback: Duration = .milliseconds(100)

    private final class SceneLink {
        let link: UIUpdateLink
        /// Waiting for a UI update to begin committing.
        var pending: [Request] = []
        /// Run when the update now committing has finished.
        var armed: [Request] = []

        init(link: UIUpdateLink) { self.link = link }
    }

    private static var links: [ObjectIdentifier: SceneLink] = [:]
    private static var actions: [Request: () -> Void] = [:]
    private static var observesScenes = false

    /// Requests not yet run or cancelled.
    static var waitingCount: Int { actions.count }
    /// Scenes with a live link.
    static var linkedSceneCount: Int { links.count }

    /// Runs `action` after Core Animation commits, in `scene`, the next UI
    /// update that begins after this call, or after `fallback` if that comes
    /// first. With no scene, or one in the background, it runs now and
    /// returns nil.
    @discardableResult
    static func afterNextCommit(in scene: UIWindowScene?, _ action: @escaping () -> Void) -> Request? {
        guard let scene, scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive
        else {
            action()
            return nil
        }
        observeScenes()
        let request = Request(id: UUID())
        actions[request] = action
        let entry = links[ObjectIdentifier(scene)] ?? makeLink(for: scene)
        entry.pending.append(request)
        // Asks for that update even if nothing else on screen changes.
        entry.link.requiresContinuousUpdates = true
        entry.link.isEnabled = true
        Task { @MainActor in
            try? await Task.sleep(for: fallback)
            run(request)
        }
        return request
    }

    /// Drop `request` without running it.
    static func cancel(_ request: Request) {
        actions[request] = nil
    }

    private static func run(_ request: Request) {
        actions.removeValue(forKey: request)?()
    }

    private static func makeLink(for scene: UIWindowScene) -> SceneLink {
        let entry = SceneLink(link: UIUpdateLink(windowScene: scene))
        entry.link.addAction(to: .beforeCATransactionCommit) { [weak entry] _, _ in
            guard let entry else { return }
            entry.armed.append(contentsOf: entry.pending)
            entry.pending.removeAll()
        }
        entry.link.addAction(to: .afterCATransactionCommit) { [weak entry] link, _ in
            guard let entry else { return }
            let due = entry.armed
            entry.armed.removeAll()
            if entry.pending.isEmpty {
                link.requiresContinuousUpdates = false
                link.isEnabled = false
            }
            for request in due { run(request) }
        }
        links[ObjectIdentifier(scene)] = entry
        return entry
    }

    private static func observeScenes() {
        guard !observesScenes else { return }
        observesScenes = true
        for name in [UIScene.didEnterBackgroundNotification, UIScene.didDisconnectNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                let key = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated { release(key) }
            }
        }
    }

    /// The scene stopped drawing: run what waited on it and drop its link.
    private static func release(_ key: ObjectIdentifier?) {
        guard let key, let entry = links.removeValue(forKey: key) else { return }
        entry.link.requiresContinuousUpdates = false
        entry.link.isEnabled = false
        for request in entry.armed + entry.pending { run(request) }
    }
}
#endif

extension EnvironmentValues {
    /// The window's top safe area, set by `PhoneDetailPageSurface` for pages
    /// that extend beneath it.
    @Entry var detailPageTopSafeArea: CGFloat = 0

    /// The vertical span of a split page's artwork, from its top, that the
    /// sections leave clear. Nil outside a split page's artwork.
    @Entry var detailSplitCoverSlot: ClosedRange<CGFloat>? = nil

    /// The width a detail page is presented at, known before its views
    /// measure themselves. Zero when the presenter does not set it.
    @Entry var detailPageWidthHint: CGFloat = 0

    /// Set inside a single-column detail page that lays its hero and
    /// sections out in a centred column (see
    /// `PhoneDetailHeroLayout.usesCenteredColumn`): the open iPhone Duo in
    /// portrait. False everywhere else.
    @Entry var detailUsesCenteredColumn = false

    /// Set inside a flat Open iPhone Duo landscape detail page using the
    /// full-bleed cinema canvas paired with iOS 27.1's native trailing vertical
    /// action rail.
    @Entry var detailUsesDuoLandscapeCanvas = false

    #if os(macOS)
    /// The detail page's height in the window, set by `PhoneDetailPageSurface`.
    /// Zero until measured.
    @Entry var detailPageVisibleHeight: CGFloat = 0
    #endif
}

extension View {
    /// Marks the end of the section a split page's content pane shows whole
    /// before any scrolling, such as a series' episode rail with its titles.
    func splitPaneLeadEnd() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: SplitPaneLeadEndKey.self,
                    value: proxy.frame(in: .named(SplitPaneLeadEndKey.space)).maxY
                )
            }
        }
    }
}

/// Set by a split sidebar that embeds the cover itself (audiobooks), so the
/// right pane starts near the top instead of leaving backdrop runway.
struct SplitSidebarOwnsCoverKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Set by artwork that draws a cover in `detailSplitCoverSlot`, so the split
/// page keeps its lower shade off the cover.
struct SplitCoverAboveSectionsKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Where the marked lead section ends, measured from the top of the content
/// pane's sections.
private struct SplitPaneLeadEndKey: PreferenceKey {
    static let space = "splitPaneContent"
    static let defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        value = nextValue() ?? value
    }
}

private struct PageGeometry: Equatable {
    var size: CGSize = .zero
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0

    /// The whole window, side insets included: the artwork runs under the
    /// iPhone Duo's status column too.
    var windowWidth: CGFloat { leadingInset + size.width + trailingInset }

    /// A 16:9 backdrop across the window, kept short enough that the
    /// sections below it start on screen.
    var artworkHeight: CGFloat {
        min(windowWidth * 9 / 16, size.height * 0.85)
    }

    /// Moves the artwork's center from the window's center to the middle of
    /// what the sidebar leaves uncovered, between it and the trailing edge.
    var artworkShift: CGFloat {
        let sidebarEnd = leadingInset + sidebarWidth + 2 * PhoneDetailHeroLayout.splitSidebarMargin
        // (sidebarEnd + windowWidth) / 2, less the window's own center.
        return sidebarEnd / 2
    }

    /// Wide enough for the five labelled actions in a row. On iPhone Duo the
    /// sidebar ends well before the fold.
    var sidebarWidth: CGFloat {
        PhoneDetailHeroLayout.splitSidebarWidth(forPageWidth: size.width)
    }
}
#endif
